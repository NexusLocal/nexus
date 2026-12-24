import Foundation
import NexusCore
import NexusIPC
import NexusMongoDB
import NexusRuntime
import NexusSQL
import NexusSupervisor

// The restore points of MongoDB: an archive of mongodump. MongoDB has no rename of a whole database. So
// the way back loads each collection under a new name in the same database, and then gives each one
// its own name. A rename takes some milliseconds and removes the old collection in the same step.
struct MongoDBPointEngine: PointEngine {
    static let dumpFile = "database.archive.gz"
    static let noteFile = "mongodb-swap.json"
    private static let buckets = "system.buckets."

    let address: MongoDBAddress
    let database: String
    let command: URL
    let work: URL

    // What the renames need to go on after a stop of nexusd or of the server.
    struct Note: Codable, Sendable, Equatable {
        let database: String
        // The start of the new names.
        let prefix: String
        let source: String
        let file: String
        let collections: [MongoDBCollection]
    }

    private func withServer<Value: Sendable>(_ work: (MongoDBServer) async throws -> Value) async throws -> Value {
        let server = MongoDBServer(try await MongoDBConnection.connect(port: address.port, account: address.account))

        do {
            let value = try await work(server)
            await server.connection.disconnect()
            return value
        } catch {
            await server.connection.disconnect()
            throw error
        }
    }

    func measure() async throws -> DatabaseMeasure {
        let size = try await withServer { try await $0.size(of: database) }

        guard size.collections > 0 else {
            throw PointDatabaseMissing(description: "\(address.name) has no database \(database).")
        }

        return DatabaseMeasure(bytes: size.documents, diskBytes: size.disk, tables: size.collections)
    }

    func hasChanged(since date: Date, content: PointContent) async throws -> Bool {
        try await withServer { try await $0.hasWrites(to: database, since: date) }
    }

    // MongoDB makes a database with its first collection.
    func createEmpty() async throws {}

    // MARK: Save

    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent {
        let collections = try await withServer { try await $0.collectionList(of: database) }
        let version = try await withServer { try await $0.version() }

        try await dump(to: folder.appending(path: Self.dumpFile), progress: progress)
        return PointContent(file: Self.dumpFile, serverVersion: version, mongoDBDatabase: database, mongoDBCollections: collections)
    }

    private func dump(to file: URL, progress: TaskProgress) async throws {
        let transfer = MongoDBTransfer(tools: address.tools, work: work)
        let dump = try transfer.dumpCommand(MongoDBTransfer.local(port: address.port, account: address.account), database: database)

        try await DumpFile.write(dump, plan: DumpPackPlan(), command: command, to: file, observer: { progress.count($0.count) }) { [database] in
            "mongodump wrote nothing for \(DumpFile.quietLimitText), so Nexus stopped it. A program can hold a lock on \(database)."
        }
    }

    // MARK: Go back

    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        guard let file = content.file.map({ folder.appending(path: $0) }), let source = content.mongoDBDatabase, let collections = content.mongoDBCollections else {
            throw RestorePointDamaged()
        }

        try await MySQLPointEngine.checkFile(file)
        progress.start(total: await NexusEngine.sqlSize(of: file, container: .gzip), tables: collections.count)

        let note = Note(database: database, prefix: Self.prefix(id), source: source, file: file.path(percentEncoded: false), collections: collections)
        try await load(note, progress: progress)
        try await withServer { try await $0.waitForJournal("\(note.prefix)journal", in: database) }

        try JSONEncoder().encode(note).write(to: journal.appending(path: Self.noteFile), options: .atomic)
        try Task.checkCancellation()

        return PointReturn(problem: try await Task { try await finish(note) }.value)
    }

    // The note comes after the load. So with a note, each new collection is complete and gets its name.
    func recover(from journal: URL, id: String) async throws -> PointReturn? {
        guard let note = try PointJournal.note(Note.self, at: journal.appending(path: Self.noteFile)) else {
            try await dropNewCollections(Self.prefix(id))
            return nil
        }

        return PointReturn(problem: try await finish(note))
    }

    private static func prefix(_ id: String) -> String {
        "\(HelperDatabase.name(.new, id: id))."
    }

    // A document can be older than the validation rule of its collection. Without the bypass,
    // mongorestore stops there. A capped collection needs the order of its documents, and only one
    // worker keeps it. A view reads other collections by their names, and a time series collection
    // has no rename before 9.0. So these come in finish.
    private func load(_ note: Note, progress: TaskProgress) async throws {
        let others = note.collections.filter { $0.kind != .normal || $0.name == MongoDBCollection.functions }
        let names = ["--nsFrom=\(Self.pattern(note.source))", "--nsTo=\(Self.escaped(note.database)).\(Self.escaped(note.prefix))*"]
        let excluded = others.map { "--nsExclude=\(Self.pattern(note.source, $0.name))" } + ["--nsExclude=\(Self.escaped(note.source)).system.*"]

        if note.collections.contains(where: { $0.kind == .normal && $0.name != MongoDBCollection.functions }) {
            try await restore(note, ["--nsInclude=\(Self.pattern(note.source))"] + excluded + names + ["--numParallelCollections=2", "--numInsertionWorkersPerCollection=4"], progress: progress)
        }

        let capped = note.collections.filter { $0.kind == .capped }

        if !capped.isEmpty {
            try await restore(note, capped.map { "--nsInclude=\(Self.pattern(note.source, $0.name))" } + names + ["--maintainInsertionOrder"], progress: nil)
        }

        // Only a check that these load, because finish loads them in their own place.
        let series = note.collections.filter { $0.kind == .timeSeries }

        if !series.isEmpty {
            try await restore(note, Self.includes(series, of: note) + Self.newNames(series, of: note), progress: nil)

            for collection in series {
                try await withServer { try await $0.drop("\(note.prefix)\(collection.name)", in: note.database) }
            }
        }
    }

    // mongodump keeps the documents of a time series collection in a collection of its own.
    private static func includes(_ series: [MongoDBCollection], of note: Note) -> [String] {
        series.flatMap { ["--nsInclude=\(pattern(note.source, $0.name))", "--nsInclude=\(pattern(note.source, "\(buckets)\($0.name)"))"] }
    }

    // MongoDB accepts system.buckets only at the start of a name. So the new name goes after it.
    private static func newNames(_ series: [MongoDBCollection], of note: Note) -> [String] {
        series.flatMap { collection in
            ["", buckets].flatMap { start in
                ["--nsFrom=\(pattern(note.source, "\(start)\(collection.name)"))", "--nsTo=\(pattern(note.database, "\(start)\(note.prefix)\(collection.name)"))"]
            }
        }
    }

    private func restore(_ note: Note, _ options: [String], progress: TaskProgress?) async throws {
        let transfer = MongoDBTransfer(tools: address.tools, work: work)
        let restore = try transfer.restoreCommand(MongoDBTransfer.local(port: address.port, account: address.account), options: options + ["--stopOnError", "--bypassDocumentValidation", "--writeConcern=1"])
        let reader = NexusEngine.reader(of: URL(filePath: note.file), container: .gzip, dump: nil)

        try await CommandRunner.pipe(reader, into: restore) { data in
            progress?.count(data.count)
        }
    }

    // The renames, and then what has no rename. Each step can run again after a stop.
    private func finish(_ note: Note) async throws -> String? {
        let wanted = Set(note.collections.map(\.name))

        let now = try await withServer { server in
            let before = try await server.collectionList(of: note.database)
            let loaded = before.filter { $0.name.hasPrefix(note.prefix) }
            let names = Set(loaded.map { String($0.name.dropFirst(note.prefix.count)) })

            // A rename replaces a normal collection with the same name, and refuses a view.
            for collection in before where [.view, .timeSeries].contains(collection.kind) && names.contains(collection.name) {
                try await server.drop(collection.name, in: note.database)
            }

            for collection in loaded {
                try await server.rename(collection.name, to: String(collection.name.dropFirst(note.prefix.count)), in: note.database)
            }

            let now = try await server.collectionList(of: note.database)

            for collection in now where !wanted.contains(collection.name) || [.view, .timeSeries].contains(collection.kind) {
                if collection.name == MongoDBCollection.functions {
                    continue
                }

                try await server.drop(collection.name, in: note.database)
            }

            return now
        }

        // mongorestore --drop does not drop system.js, and an old function would stay.
        if now.contains(where: { $0.name == MongoDBCollection.functions }) {
            try await withServer { try await $0.removeAllDocuments(of: MongoDBCollection.functions, in: note.database) }
        }

        let last = note.collections.filter { $0.kind == .view || $0.kind == .timeSeries || $0.name == MongoDBCollection.functions }

        guard !last.isEmpty else {
            return nil
        }

        let names = ["--nsFrom=\(Self.pattern(note.source))", "--nsTo=\(Self.pattern(note.database))"]

        do {
            try await restore(note, Self.includes(last, of: note) + names, progress: nil)
            return nil
        } catch let error as CommandError {
            // Without a server this throws, and recover does the last step again later.
            _ = try await withServer { try await $0.version() }

            return "Not every view, time series collection or stored function of \(note.database) is back. \(ErrorText.plain(error))"
        }
    }

    private func dropNewCollections(_ prefix: String) async throws {
        try await withServer { server in
            for collection in try await server.collectionList(of: database) where collection.name.hasPrefix(prefix) {
                try await server.drop(collection.name, in: database)
            }
        }
    }

    // mongorestore reads * as a wildcard and \ as an escape.
    private static func escaped(_ name: String) -> String {
        name.replacing("\\", with: "\\\\").replacing("*", with: "\\*")
    }

    private static func pattern(_ database: String, _ collection: String? = nil) -> String {
        "\(escaped(database)).\(collection.map(escaped) ?? "*")"
    }

    // MARK: Export

    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        try await dump(to: file, progress: progress)
        return PointExport(loadCommand: Self.loadCommand(file, database: database))
    }

    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        guard let source = content.file.map({ folder.appending(path: $0) }) else {
            throw RestorePointDamaged()
        }

        try DumpFile.copy(source, to: file)
        return PointExport(loadCommand: Self.loadCommand(file, database: content.mongoDBDatabase ?? database))
    }

    // mongorestore --db=other loads nothing from an archive and gives no error. Without the last two
    // options it skips documents or changes their order.
    static func loadCommand(_ file: URL, database: String) -> String {
        "mongorestore --gzip --archive='\(file.lastPathComponent)' --nsFrom='\(database).*' --nsTo='\(database).*' --bypassDocumentValidation --maintainInsertionOrder"
    }
}
