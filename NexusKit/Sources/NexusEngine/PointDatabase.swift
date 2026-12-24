import Foundation
import NexusCore
import NexusIPC
import NexusRuntime

// The database of a restore point with a connection to its server, and the engine of its kind.
struct PointDatabase: Sendable {
    // nil for a file of SQLite.
    let kind: DatabaseKind?
    let engine: any PointEngine
    // The files of the connection. The caller removes the folder. SQLite has none.
    var work: URL?
    var tools: DatabaseTools?
    var client: DatabaseClient?
    // MongoDB has no client program.
    var address: MongoDBAddress?
    var dataFolder: String?
    var workspace: String?

    func removeWork() {
        if let work {
            try? FileManager.default.removeItem(at: work)
        }
    }

    // PostgreSQL 18 and 19 clone one database inside the server.
    private var clonesInServer: Bool {
        kind == .postgresql && tools.map { !VersionLine.isOlder($0.runtime.line, than: "18") } == true
    }

    // mongodump of one database reads its collections one after the other, so the dump is not one moment.
    // It always needs a clone.
    func savesFromClone(_ measure: DatabaseMeasure) -> Bool {
        guard dataFolder != nil, !clonesInServer else {
            return false
        }

        return kind == .mongodb || isLarge(measure)
    }

    func isLarge(_ measure: DatabaseMeasure) -> Bool {
        measure.bytes >= NexusEngine.largeDatabase
    }

    // A dump with gzip had 25 to 40% of the size of the data in the tests. Rows that do not compress
    // need more.
    func needsForSave(_ measure: DatabaseMeasure) -> Int64 {
        clonesInServer || kind == nil ? 0 : measure.bytes / 2
    }

    // The loaded database next to the old one, and the dump of the state of now.
    func needsForGoingBack(_ measure: DatabaseMeasure, stored: Int64) -> Int64 {
        guard !clonesInServer else {
            return 0
        }

        return (engine.keepsOldState ? 0 : needsForSave(measure)) + max(stored, measure.diskBytes)
    }
}

extension NexusEngine {
    // Work that a stop ended in the middle ends before the caller uses the database.
    func pointDatabase(_ target: RestorePointTarget) async throws -> PointDatabase {
        let database = try await connectedPointDatabase(target)

        if case .server(let server, _) = target {
            await endInterruptedWork(on: server)
        }

        return database
    }

    // A stopped server starts, as for an import. The caller removes the work folder.
    func connectedPointDatabase(_ target: RestorePointTarget, startsServer: Bool = true) async throws -> PointDatabase {
        guard case .server(let server, let name) = target else {
            guard case .file(let path) = target else {
                throw RuntimeError.unsupported("Nexus does not know this kind of database.")
            }

            return PointDatabase(kind: nil, engine: SQLitePointEngine(file: path))
        }

        let database = try DatabaseName.validated(name)
        let instance = server.instanceID

        guard let tools = await databaseRuntime(instance) else {
            throw RuntimeError.unsupported("Nexus has no database instance \(instance). See: nexus db list")
        }

        if case .instance = server, await supervisor.state(of: instance)?.isActive != true {
            guard startsServer else {
                throw RuntimeError.unsupported("\(instance) does not run.")
            }

            _ = try await serialWeb { try await self.start(instance) }
        }

        let dataFolder = try await dataFolder(of: server, tools: tools)

        guard tools.kind != .mongodb else {
            try await ensureMongoDBTools()
            let address = try await mongoDBAddress(server)
            var found = try pointDatabase(at: address, database: database)
            found.dataFolder = dataFolder
            found.workspace = server.workspaceName
            return found
        }

        let (_, client, work) = try await client(for: server)
        var found = try pointDatabase(tools: tools, client: client, work: work, database: database)
        found.dataFolder = dataFolder
        found.workspace = server.workspaceName
        return found
    }

    // The database on a server that runs on a clone.
    func pointDatabase(tools: DatabaseTools, port: Int, account: DatabaseAccount, database: String) async throws -> PointDatabase {
        guard tools.kind != .mongodb else {
            return try pointDatabase(at: MongoDBAddress(tools: tools, name: tools.id, port: port, account: account), database: database)
        }

        let (client, work) = try preparedClient(tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: port, account: account))
        return try pointDatabase(tools: tools, client: client, work: work, database: database)
    }

    private func pointDatabase(at address: MongoDBAddress, database: String) throws -> PointDatabase {
        let work = try mongoDBWork()

        return PointDatabase(
            kind: .mongodb,
            engine: MongoDBPointEngine(address: address, database: database, command: try dumpFilterCommand(), work: work),
            work: work,
            tools: address.tools,
            address: address
        )
    }

    private func pointDatabase(tools: DatabaseTools, client: DatabaseClient, work: URL, database: String) throws -> PointDatabase {
        let command = try dumpFilterCommand()
        let engine: any PointEngine = tools.kind == .postgresql
            ? PostgreSQLPointEngine(tools: tools, client: client, database: database, command: command)
            : MySQLPointEngine(tools: tools, client: client, database: database, command: command, work: work)

        return PointDatabase(kind: tools.kind, engine: engine, work: work, tools: tools, client: client)
    }

    func pointAccount(_ server: DatabaseTarget, tools: DatabaseTools) async throws -> DatabaseAccount {
        if let account = try await workspaceServer(of: server)?.account {
            return account
        }

        return try await account(of: tools)
    }

    private func dataFolder(of server: DatabaseTarget, tools: DatabaseTools) async throws -> String {
        try await workspaceServer(of: server)?.folder ?? RealPath.trimmed(catalog.dataFolder(for: tools.runtime).path(percentEncoded: false))
    }

    private func workspaceServer(of server: DatabaseTarget) async throws -> WorkspaceDatabaseServer? {
        guard case .workspace(let site, let name, let instance) = server else {
            return nil
        }

        return try await workspaceOfSite(host: site, name: name).workspace.servers.first { $0.instance == instance }
    }
}

extension Workspace {
    func has(_ server: DatabaseTarget) -> Bool {
        guard case .workspace(_, let name, let instance) = server else {
            return false
        }

        return name == self.name && servers.contains { $0.instance == instance }
    }
}

extension DatabaseTarget {
    var workspaceName: String? {
        if case .workspace(_, let name, _) = self {
            return name
        }

        return nil
    }
}

extension RestorePointTarget {
    // A site can reach its file of SQLite through a symbolic link. The link and the file are one
    // database with one list of restore points.
    var real: RestorePointTarget {
        guard case .file(let path) = self else {
            return self
        }

        return .file(path: RealPath.ofFile(path))
    }
}

// There is nothing to save. A command that empties the database then goes on.
struct PointDatabaseMissing: Error, CustomStringConvertible {
    let description: String
}
