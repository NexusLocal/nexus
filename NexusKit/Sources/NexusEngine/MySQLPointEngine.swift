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

    func measure() async throws -> DatabaseMeasure {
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

        try await swap.checkForeignKeys(to: database)
        try await Self.checkFile(file)
        progress.start(total: await NexusEngine.sqlSize(of: file, container: .gzip), tables: progress.current.tableCount)

        let new = HelperDatabase.name(.new, id: id)
        let load = MySQLLoad(command: command, tools: tools, client: client, work: work, keepsObjectsForLater: true)

        let problem = try await replace(new: new, id: id, onlyTables: nil, settings: content.settings, journal: journal) {
            try await swap.createDatabase(new, like: database)

            let watcher = DumpWatcher(progress: progress, namesTables: true)
            let outcome = try await load.run(NexusEngine.reader(of: file, container: .gzip, dump: nil), into: new) { watcher.read($0) }

            guard case .loaded(let report) = outcome else {
                throw RuntimeError.unsupported("Nexus does not understand the file of this restore point.")
            }

            if let floats = content.exactFloats {
                let floatFile = folder.appending(path: floats)
                try await Self.checkFile(floatFile)
                _ = try await load.run(NexusEngine.reader(of: floatFile, container: .gzip, dump: nil), into: new)
            }

            return report.objects
        }

        return PointReturn(problem: problem)
    }

    // Loads into a database next to the one of the user, and then puts the tables of it in place. Until
    // the swap, an error only removes the new database.
    func replace(new: String, id: String, onlyTables: [String]?, settings: [String], journal: URL, load: () async throws -> [SQLObject]) async throws -> String? {
        let limit = try await MySQLLoad.allowLargePackets(client)
        let note: MySQLSwap.Note

        do {
            let objects = try await load()

            note = MySQLSwap.Note(
                instance: tools.id,
                live: database,
                new: new,
                old: HelperDatabase.name(.old, id: id),
                onlyTables: onlyTables,
                settings: settings,
                oldObjects: try await swap.objects(of: database),
                newObjects: objects
            )
            try JSONEncoder().encode(note).write(to: journal.appending(path: MySQLSwap.Note.file), options: .atomic)
            try Task.checkCancellation()
        } catch {
            // A stopped task stops each program that it starts. So the cleanup has a task of its own.
            await Task {
                try? await swap.drop(new)
                await MySQLLoad.restorePacketLimit(limit, client)
            }.value
            throw error
        }

        // The swap takes a moment, and a stop in the middle would only make it longer.
        return try await Task {
            defer { try? FileManager.default.removeItem(at: journal.appending(path: MySQLSwap.Note.file)) }

            do {
                let problem = try await swap.run(note)
                await MySQLLoad.restorePacketLimit(limit, client)
                return problem
            } catch {
                try? await swap.drop(new)
                try? await swap.drop(note.old)
                await MySQLLoad.restorePacketLimit(limit, client)
                throw error
            }
        }.value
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
    let description = "The file of this restore point is damaged or gone."
}
