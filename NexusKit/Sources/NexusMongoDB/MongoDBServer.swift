import Foundation
import NexusCore

public struct MongoDBDatabase: Sendable, Equatable {
    public let name: String
    public let bytes: Int64

    public init(name: String, bytes: Int64) {
        self.name = name
        self.bytes = bytes
    }
}

public struct MongoDBCollection: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case normal
        // It keeps the order of its documents and throws the oldest ones away.
        case capped
        case view
        case timeSeries = "time_series"
    }

    // The stored functions of a database.
    public static let functions = "system.js"

    public let name: String
    public let kind: Kind

    public init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }
}

// The commands that Nexus sends to a MongoDB server.
public struct MongoDBServer: Sendable {
    // Each server of Nexus is a replica set of one server, because transactions need one. A project
    // can name the set in its URL, so the name is the same in each workspace.
    public static let replicaSet = "nexus"
    public static let systemDatabases: Set<String> = ["admin", "config", "local"]

    private static let alreadyInitialized = 23
    private static let notYetInitialized = 94
    private static let namespaceExists = 48
    private static let userNotFound = 11

    public let connection: MongoDBConnection

    public init(_ connection: MongoDBConnection) {
        self.connection = connection
    }

    public func version() async throws -> String? {
        try await connection.run(["buildInfo": .int32(1)])["version"]?.string
    }

    public func isPrimary() async throws -> Bool {
        try await connection.run(["hello": .int32(1)])["isWritablePrimary"]?.bool ?? false
    }

    public func databases() async throws -> [MongoDBDatabase] {
        let answer = try await connection.run(["listDatabases": .int32(1)])

        return (answer["databases"]?.array ?? []).compactMap { value in
            guard let database = value.document, let name = database["name"]?.string, !Self.systemDatabases.contains(name) else {
                return nil
            }

            return MongoDBDatabase(name: name, bytes: database["sizeOnDisk"]?.int64 ?? 0)
        }
    }

    public func dropDatabase(_ name: String) async throws {
        try await connection.run(["dropDatabase": .int32(1)], on: name)
    }

    // The collections and views of a database, sorted by name. A database that does not exist has
    // none. The system collections of MongoDB are left out.
    public func collections(of database: String) async throws -> [String] {
        let answer = try await connection.run(["listCollections": .int32(1), "nameOnly": .bool(true), "authorizedCollections": .bool(true)], on: database)
        let names = try await allDocuments(of: answer, on: database).compactMap { $0["name"]?.string }

        return names.filter { !$0.hasPrefix("system.") }.sorted()
    }

    // MARK: Restore points

    // The collections with their kind, without the ones that MongoDB makes itself. system.js holds
    // the functions of the user.
    public func collectionList(of database: String) async throws -> [MongoDBCollection] {
        let answer = try await connection.run(["listCollections": .int32(1)], on: database)

        return try await allDocuments(of: answer, on: database).compactMap { document in
            guard let name = document["name"]?.string, !name.hasPrefix("system.") || name == MongoDBCollection.functions else {
                return nil
            }

            let kind: MongoDBCollection.Kind = switch document["type"]?.string {
            case "view": .view
            case "timeseries": .timeSeries
            default: document["options"]?.document?["capped"]?.bool == true ? .capped : .normal
            }

            return MongoDBCollection(name: name, kind: kind)
        }.sorted { $0.name < $1.name }
    }

    // The size of the documents, the size on the disk with the indexes, and the number of collections.
    public func size(of database: String) async throws -> (documents: Int64, disk: Int64, collections: Int) {
        let stats = try await connection.run(["dbStats": .int32(1)], on: database)

        return (stats["dataSize"]?.int64 ?? 0, stats["totalSize"]?.int64 ?? 0, Int(stats["collections"]?.int64 ?? 0))
    }

    // The documents move without a copy, inside one database. The old collection goes in the same step.
    public func rename(_ collection: String, to name: String, in database: String) async throws {
        try await connection.run(["renameCollection": .string("\(database).\(collection)"), "to": .string("\(database).\(name)"), "dropTarget": .bool(true)])
    }

    public func drop(_ collection: String, in database: String) async throws {
        try await connection.run(["drop": .string(collection)], on: database)
    }

    // The log of the replica set has each write with its time. MongoDB starts at the entry of ts, so this
    // reads only the newer ones. The log has a limited size. When it does not reach back to date, its
    // oldest entry is newer, and a write can be gone from it.
    public func hasWrites(to database: String, since date: Date) async throws -> Bool {
        let log = "oplog.rs"
        let oldest = try await connection.run(["find": .string(log), "limit": .int32(1), "projection": .document(["wall": .int32(1), "ts": .int32(1)])], on: "local")

        guard let start = oldest["cursor"]?.document?["firstBatch"]?.array?.first?.document?["ts"], Self.seconds(start) <= date.timeIntervalSince1970 else {
            return true
        }

        let names = Self.regex("^\(NSRegularExpression.escapedPattern(for: database))\\.")
        let filter: BSONDocument = [
            "ts": .document(["$gte": Self.timestamp(date)]),
            "$or": .array([.document(["ns": names]), .document(["o.applyOps.ns": names])]),
        ]
        let answer = try await connection.run(["find": .string(log), "filter": .document(filter), "limit": .int32(1)], on: "local")

        return answer["cursor"]?.document?["firstBatch"]?.array?.isEmpty == false
    }

    // A timestamp has a counter in its first 4 bytes and the seconds in its last 4.
    private static func timestamp(_ date: Date) -> BSONValue {
        let seconds = UInt32(clamping: Int64(date.timeIntervalSince1970))
        return .other(type: 0x11, bytes: Data(count: 4) + withUnsafeBytes(of: seconds.littleEndian) { Data($0) })
    }

    private static func seconds(_ timestamp: BSONValue) -> Double {
        guard case .other(0x11, let bytes) = timestamp, bytes.count == 8 else {
            return .infinity
        }

        return Double(bytes.suffix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    private static func regex(_ pattern: String) -> BSONValue {
        .other(type: 0x0B, bytes: Data(pattern.utf8) + Data(count: 2))
    }

    // MongoDB writes its journal to the disk 10 times each second. This write waits for that, and the
    // journal then also has all writes before it. The collection exists only for a moment.
    public func waitForJournal(_ collection: String, in database: String) async throws {
        try await connection.run(["create": .string(collection), "writeConcern": .document(["w": .int32(1), "j": .bool(true)])], on: database)
        try await drop(collection, in: database)
    }

    public func removeAllDocuments(of collection: String, in database: String) async throws {
        try await connection.run(["delete": .string(collection), "deletes": .array([.document(["q": .document([:]), "limit": .int32(0)])])], on: database)
    }

    // The answer of a command with a cursor has the first batch. getMore gives the next ones until
    // the id of the cursor is 0.
    private func allDocuments(of answer: BSONDocument, on database: String) async throws -> [BSONDocument] {
        var cursor = answer["cursor"]?.document
        var documents = (cursor?["firstBatch"]?.array ?? []).compactMap(\.document)

        while let id = cursor?["id"], id.int64 != 0, let namespace = cursor?["ns"]?.string {
            let collection = String(namespace.dropFirst(database.count + 1))
            cursor = try await connection.run(["getMore": id, "collection": .string(collection)], on: database)["cursor"]?.document
            documents += (cursor?["nextBatch"]?.array ?? []).compactMap(\.document)
        }

        return documents
    }

    // MARK: The replica set

    // A new data folder has no set. A folder that has one keeps it.
    public func initiateReplicaSet(port: Int) async throws {
        let configuration: BSONDocument = [
            "_id": .string(Self.replicaSet),
            "members": .array([.document(["_id": .int32(0), "host": .string(Self.address(port))])]),
        ]

        do {
            try await connection.run(["replSetInitiate": .document(configuration)])
        } catch MongoDBError.command(_, _, Self.alreadyInitialized) {
            return
        }
    }

    // The port in the configuration of the set. It is nil when the folder has no set.
    public func replicaSetPort() async throws -> Int? {
        try await storedConfiguration().flatMap { $0["members"]?.array?.first?.document?["host"]?.string }.flatMap(Self.port)
    }

    // The server must run without --replSet, on a port that no program of the user knows. A clone
    // has the address of the main server, and that set cannot start on another port. A new id keeps
    // the two sets apart.
    public func moveReplicaSet(toPort port: Int, id: Data = Data((0..<12).map { _ in UInt8.random(in: .min ... .max) })) async throws {
        guard var configuration = try await storedConfiguration() else {
            return
        }

        guard let moved = Self.moved(configuration, toPort: port, id: id) else {
            throw MongoDBError.invalidAnswer
        }

        configuration = moved

        let answer = try await connection.run([
            "update": .string("system.replset"),
            "updates": .array([.document(["q": .document(["_id": configuration["_id"] ?? .string(Self.replicaSet)]), "u": .document(configuration)])]),
        ], on: "local")

        guard answer["n"]?.int64 == 1, answer["writeErrors"] == nil else {
            throw MongoDBError.invalidAnswer
        }
    }

    static func moved(_ configuration: BSONDocument, toPort port: Int, id: Data) -> BSONDocument? {
        guard let members = configuration["members"]?.array, members.count == 1, var member = members[0].document else {
            return nil
        }

        var moved = configuration
        var settings = configuration["settings"]?.document ?? [:]

        member["host"] = .string(address(port))
        settings["replicaSetId"] = .objectID(id)
        moved["members"] = .array([.document(member)])
        moved["settings"] = .document(settings)

        return moved
    }

    private func storedConfiguration() async throws -> BSONDocument? {
        let answer = try await connection.run(["find": .string("system.replset"), "limit": .int32(1)], on: "local")
        return answer["cursor"]?.document?["firstBatch"]?.array?.first?.document
    }

    static func address(_ port: Int) -> String {
        "127.0.0.1:\(port)"
    }

    static func port(ofAddress address: String) -> Int? {
        address.split(separator: ":").last.flatMap { Int($0) }
    }

    // MARK: The lock for a clone

    // The lock stays after the end of the connection. So the caller must unlock, also after a
    // failed clone. Each call adds one lock, and unlock removes one.
    public func lock() async throws {
        try await connection.run(["fsync": .int32(1), "lock": .bool(true)])
    }

    public func unlock() async throws {
        try await connection.run(["fsyncUnlock": .int32(1)])
    }

    // currentOp tells only whether the server has a lock, not how many.
    public func isLocked() async throws -> Bool {
        try await connection.run(["currentOp": .int32(1)])["fsyncLock"]?.bool == true
    }

    // MARK: The account

    // A user of the database admin with the role root. An existing user gets the new password.
    public func setUser(_ account: DatabaseAccount) async throws {
        let password: BSONValue = .string(account.password)

        do {
            try await connection.run(["updateUser": .string(account.user), "pwd": password])
        } catch MongoDBError.command(_, _, Self.userNotFound) {
            try await createUser(account)
        }
    }

    // The localhost exception of a server with a login and no user permits only this command. So the
    // first user comes without the check of setUser.
    public func createUser(_ account: DatabaseAccount) async throws {
        try await connection.run(["createUser": .string(account.user), "pwd": .string(account.password), "roles": .array([.string("root")])])
    }

    public func dropUser(_ name: String) async throws {
        do {
            try await connection.run(["dropUser": .string(name)])
        } catch MongoDBError.command(_, _, Self.userNotFound) {
            return
        }
    }
}
