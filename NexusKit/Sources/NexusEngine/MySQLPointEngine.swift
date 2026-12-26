import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSQL
import NexusSupervisor

// The restore points of MySQL and MariaDB: a dump with gzip, and the loader and the swap to go back.
struct MySQLPointEngine: PointEngine {
    let tools: DatabaseTools
    let client: DatabaseClient
    let database: String
    let command: URL
    let work: URL

    private var point: MySQLPoint {
        MySQLPoint(tools: tools, client: client, command: command, work: work)
    }

    private var swap: MySQLSwap {
        MySQLSwap(tools: tools, client: client, command: command, work: work)
    }

    // The server forgets the times of the changes at its stop, and the files of the tables keep them.
    // The server writes a change into the file some time after it. So a change just before a save can
    // count as one after it.
    func hasChanged(since date: Date, content: PointContent) async throws -> Bool {
        let folder = "\(try await client.query("SELECT @@datadir"))\(Self.folderName(of: database))"
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []

        return FileTime.newest(of: files.map { "\(folder)/\($0)" }).map { $0 > date } ?? true
    }

    // The server writes other characters than letters, digits and _ as @ with 4 hexadecimal digits.
    static func folderName(of database: String) -> String {
        database.unicodeScalars.map { scalar in
            scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_" ? String(scalar) : String(format: "@%04x", scalar.value)
        }.joined()
    }

    // The settings of the point give it its character set and its comment.
    func createEmpty() async throws {
        try await swap.createDatabase(database, like: nil)
    }

    func measure() async throws -> DatabaseMeasure {
        try await client.checkExists(database)

        let answer = try await client.queryWithCurrentSizes("SELECT COALESCE(SUM(DATA_LENGTH), 0), COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0), COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLName.string(database)) AND TABLE_TYPE = 'BASE TABLE'")
        let values = answer.split(separator: "\t").compactMap { Int64($0) }

        guard values.count == 3 else {
            throw RuntimeError.unsupported("Nexus cannot read the size of \(database): \(answer)")
        }

        return DatabaseMeasure(bytes: values[0], diskBytes: values[1], tables: Int(values[2]))
    }

    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent {
        let watcher = DumpWatcher(progress: progress, namesTables: true)
        return try await point.save(database, into: folder) { watcher.read($0) }
    }

    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        guard let file = content.file.map({ folder.appending(path: $0) }) else {
            throw RuntimeError.unsupported("This restore point has no file.")
        }

        try await client.checkForeignKeys(to: database)
        try await Self.checkFile(file)
        progress.start(total: await NexusEngine.sqlSize(of: file, container: .gzip), tables: progress.current.tableCount)

        let new = HelperDatabase.name(.new, id: id)
        let load = MySQLLoad(command: command, tools: tools, client: client, work: work, keepsObjectsForLater: true)

        let problem = try await replace(new: new, id: id, onlyItsTables: false, settings: content.settings, journal: journal) {
            try await swap.createDatabase(new, like: database)

            let watcher = DumpWatcher(progress: progress, namesTables: true)
            let outcome = try await load.run(NexusEngine.reader(of: file, container: .gzip, dump: nil), into: new) { watcher.read($0) }

            switch outcome {
            case .notUnderstood(let reason):
                throw RuntimeError.unsupported("Nexus does not understand the file of this restore point. \(reason)")
            case .loaded(let report):
                if let floats = content.exactFloats {
                    let floatFile = folder.appending(path: floats)
                    try await Self.checkFile(floatFile)
                    _ = try await load.run(NexusEngine.reader(of: floatFile, container: .gzip, dump: nil), into: new)
                }

                return report.objects
            }
        }

        return PointReturn(problem: problem)
    }

    // An import that replaces only the tables of the file. The other tables stay. After an error, the
    // database has its old state. loadCommand loads a file that the loader does not understand. Returns
    // what the user must know.
    func replaceTables(with reader: Command, loader: MySQLLoad, loadCommand: (String) -> Command, id: String, journal: URL, observer: () -> (@Sendable (Data) -> Void)?) async throws -> String? {
        let new = HelperDatabase.name(.new, id: id)
        var loader = loader
        loader.keepsObjectsForLater = true
        var changedValues: String?

        let result = try await orRecover(id: id, journal: journal) {
            let problem = try await replace(new: new, id: id, onlyItsTables: true, settings: [], journal: journal) {
                try await swap.createDatabase(new, like: database)

                switch try await loader.run(reader, into: new, observer: observer()) {
                case .loaded(let report):
                    changedValues = SQLLoadReport.notice(of: report.changedRows, server: tools.kind.displayName)
                    return report.objects
                case .notUnderstood:
                    try await EmptyDatabase.make(new, settings: try await EmptyDatabase.settings(of: new, on: client), on: client)
                    try await DumpEnd.pipe(reader, into: loadCommand(new), observer: observer())
                    return try await swap.takeObjects(of: new)
                }
            }

            return PointReturn(problem: problem)
        }

        let notices = [changedValues, result.problem].compactMap { $0 }
        return notices.isEmpty ? nil : notices.joined(separator: " ")
    }

    // Loads into a database next to the one of the user, and then puts the tables of it in place. After
    // an error, recover removes the new database.
    private func replace(new: String, id: String, onlyItsTables: Bool, settings: [String], journal: URL, load: () async throws -> [SQLObject]) async throws -> String? {
        try await MySQLLoad.withLargePackets(client) {
            try await loadAndSwap(new: new, id: id, onlyItsTables: onlyItsTables, settings: settings, journal: journal, load: load)
        }
    }

    private func loadAndSwap(new: String, id: String, onlyItsTables: Bool, settings: [String], journal: URL, load: () async throws -> [SQLObject]) async throws -> String? {
        let objects = try await load()
        let onlyTables = onlyItsTables ? try await swap.replacedTables(live: database, new: new) : nil
        var movedKeys: [MySQLMovedKey]?

        if let onlyTables {
            try await swap.checkViews(of: objects, live: database, replaced: onlyTables)
            let keys = try await swap.movedKeys(live: database, new: new, replaced: onlyTables)
            try await swap.check(keys, live: database, new: new)
            movedKeys = keys
        }

        let note = MySQLSwap.Note(
            instance: tools.id,
            live: database,
            new: new,
            old: HelperDatabase.name(.old, id: id),
            onlyTables: onlyTables,
            settings: settings,
            oldObjects: try await swap.objects(of: database),
            newObjects: objects,
            lateTables: try await swap.lateTables(live: database, new: new, onlyTables: onlyTables),
            movedKeys: movedKeys
        )
        try Self.write(note, to: journal)
        try Task.checkCancellation()

        // The swap takes a moment, and a stop in the middle would only make it longer.
        return try await Task { try await swap.run(note) }.value
    }

    private static func write(_ note: MySQLSwap.Note, to journal: URL) throws {
        try JSONEncoder().encode(note).write(to: journal.appending(path: MySQLSwap.Note.file), options: .atomic)
    }

    func hasStopped(since begin: ContinuousClock.Instant) async -> Bool {
        guard let answer = try? await client.rows("SHOW GLOBAL STATUS LIKE 'Uptime'").first?.last, let uptime = Double(answer) else {
            return true
        }

        // The server counts whole seconds.
        return uptime + 1 < (ContinuousClock.now - begin).inSeconds
    }

    func recover(from journal: URL, id: String) async throws -> PointReturn? {
        guard let note = try PointJournal.note(MySQLSwap.Note.self, at: journal.appending(path: MySQLSwap.Note.file)) else {
            try await swap.drop(HelperDatabase.name(.new, id: id))
            return nil
        }

        let end = try await swap.recover(note) { try Self.write($0, to: journal) }

        guard case .moved(let problem) = end else {
            return nil
        }

        return PointReturn(problem: problem)
    }

    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        let watcher = DumpWatcher(progress: progress, namesTables: true)
        return PointExport(notice: try await point.export(database, to: file, compresses: format == .sqlGzip) { watcher.read($0) })
    }

    // The dump of a restore point holds what belongs to this server. So it goes through the filter
    // again.
    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        guard let source = content.file.map({ folder.appending(path: $0) }) else {
            throw RuntimeError.unsupported("This restore point has no file.")
        }

        progress.start(total: await NexusEngine.sqlSize(of: source, container: .gzip))

        let plan = DumpPackPlan(compresses: format == .sqlGzip, isForOtherServers: true, lastLine: MySQLPoint.lastLine)
        try await DumpFile.write(NexusEngine.reader(of: source, container: .gzip, dump: nil), plan: plan, command: command, to: file, observer: { progress.count($0.count) }) {
            "The file of the restore point cannot be read."
        }

        return PointExport(notice: content.notice?.replacing("this restore point", with: "this file"))
    }

    // One wrong byte in the file would stop the load after minutes.
    static func checkFile(_ file: URL) async throws {
        let path = file.path(percentEncoded: false)

        guard FileManager.default.fileExists(atPath: path) else {
            throw RestorePointDamaged()
        }

        do {
            try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: ["-t", path]))
        } catch is CommandError {
            throw RestorePointDamaged()
        }
    }
}

struct RestorePointDamaged: Error, CustomStringConvertible {
    let description = RestorePointText.damagedFile
}
