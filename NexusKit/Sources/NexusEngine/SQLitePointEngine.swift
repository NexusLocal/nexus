import Darwin
import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces
import SQLite3

// The restore points of a file of SQLite. The save is a clone of the file while Nexus holds the write
// lock. The clone also needs the -wal file, because the newest writes are still in it. The lock also
// lets SQLite repair the file after a program that stopped in the middle of a write.
struct SQLitePointEngine: PointEngine {
    static let pointFile = "database.sqlite"
    private static let sqlite = URL(filePath: "/usr/bin/sqlite3")
    private static let lockSeconds: Int32 = 15

    // The real path. A clone of a symbolic link is only a link.
    let file: String

    init(file: String) {
        self.file = RealPath.trimmed(file)
    }

    private var name: String { (file as NSString).lastPathComponent }

    func measure() async throws -> DatabaseMeasure {
        guard FileManager.default.fileExists(atPath: file) else {
            throw PointDatabaseMissing(description: "\(file) does not exist.")
        }

        let bytes = (NexusEngine.fileSize(URL(filePath: file)) ?? 0) + (NexusEngine.fileSize(URL(filePath: "\(file)-wal")) ?? 0)
        return DatabaseMeasure(bytes: bytes, diskBytes: bytes, tables: 0)
    }

    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent {
        let target = folder.appending(path: Self.pointFile).path(percentEncoded: false)
        try await clone(to: target)
        return PointContent(file: Self.pointFile, serverVersion: String(cString: sqlite3_libversion()))
    }

    private func clone(to target: String) async throws {
        let (file, name) = (file, name)

        try await Task.detached {
            try SQLiteLock.whileHeld(on: file, name: name, seconds: Self.lockSeconds) {
                try FileClone.clone(file, to: target)

                if FileManager.default.fileExists(atPath: "\(file)-wal") {
                    try FileClone.clone("\(file)-wal", to: "\(target)-wal")
                }
            }
        }.value
    }

    // .restore writes the pages of the point into the file of the site. A program that has the file
    // open waits and then sees the old rows. A clone in the place of the file would leave such a
    // program with the file that is gone.
    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        let point = folder.appending(path: content.file ?? Self.pointFile).path(percentEncoded: false)
        let work = folder.appending(path: "restore-\(id)", directoryHint: .isDirectory)

        guard FileManager.default.fileExists(atPath: point) else {
            throw RestorePointDamaged()
        }

        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // sqlite3 can write into the file that it reads from, because it ends a -wal file. So it gets a
        // clone, and the point stays as it is.
        let source = work.appending(path: Self.pointFile).path(percentEncoded: false)
        try Self.copy(point, to: source)

        guard try await run(source, "PRAGMA quick_check(1);") == "ok" else {
            throw RestorePointDamaged()
        }

        do {
            _ = try await run(file, ".timeout \(Self.lockSeconds * 1000)", ".restore \(Self.argument(source))")
        } catch CommandError.failed(_, _, let output) where output.contains("busy") || output.contains("locked") {
            throw RuntimeError.unsupported(SQLiteLock.busyText(name))
        }

        return PointReturn()
    }

    private static func copy(_ point: String, to target: String) throws {
        try FileClone.clone(point, to: target)

        if FileManager.default.fileExists(atPath: "\(point)-wal") {
            try FileClone.clone("\(point)-wal", to: "\(target)-wal")
        }
    }

    // One file without a -wal file next to it. .backup of the file of the site never ends while a
    // program writes all the time, so it reads a clone.
    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        let work = FileManager.default.temporaryDirectory.appending(path: "nexus-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }

        let source = work.appending(path: Self.pointFile).path(percentEncoded: false)
        try await clone(to: source)
        try await write(source, to: file)
        return PointExport()
    }

    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        let work = folder.appending(path: "export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let source = work.appending(path: Self.pointFile).path(percentEncoded: false)
        try Self.copy(folder.appending(path: content.file ?? Self.pointFile).path(percentEncoded: false), to: source)
        try await write(source, to: file)
        return PointExport()
    }

    private func write(_ source: String, to file: URL) async throws {
        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        try? FileManager.default.removeItem(at: partial)
        _ = try await run(source, ".backup \(Self.argument(partial.path(percentEncoded: false)))")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: partial, to: file)
    }

    // An argument of a dot command between double quotes.
    private static func argument(_ path: String) -> String {
        "\"\(path.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\""
    }

    private func run(_ file: String, _ commands: String...) async throws -> String {
        let first = commands.dropLast().flatMap { ["-cmd", $0] }
        return try await CommandRunner.run(Command(executable: Self.sqlite, arguments: ["-batch"] + first + [file] + commands.suffix(1))).trimmed
    }
}

// The write lock of a file of SQLite, for a moment without writes.
enum SQLiteLock {
    static func busyText(_ name: String) -> String {
        "A program writes to \(name) all the time, so Nexus could not lock it. Stop that program, for example a queue worker, and try again."
    }

    static func whileHeld(on file: String, name: String, seconds: Int32, _ work: () throws -> Void) throws {
        var database: OpaquePointer?

        guard sqlite3_open_v2(file, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let reason = database.map { String(cString: sqlite3_errmsg($0)) } ?? "no reason"
            sqlite3_close(database)
            throw RuntimeError.unsupported("Nexus cannot open \(name): \(reason).")
        }

        defer { sqlite3_close(database) }

        sqlite3_busy_timeout(database, seconds * 1000)

        let result = sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil)

        guard result == SQLITE_OK else {
            guard result != SQLITE_BUSY else {
                throw RuntimeError.unsupported(busyText(name))
            }

            throw RuntimeError.unsupported("Nexus cannot lock \(name): \(database.map { String(cString: sqlite3_errmsg($0)) } ?? "no reason").")
        }

        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }

        try work()
    }
}
