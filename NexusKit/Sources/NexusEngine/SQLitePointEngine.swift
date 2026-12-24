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

    // The real path. SQLite keeps the -wal file next to the real file and not next to a link.
    let file: String

    init(file: String) {
        self.file = RealPath.ofFile(file)
    }

    func measure() async throws -> DatabaseMeasure {
        guard FileManager.default.fileExists(atPath: file) else {
            throw PointDatabaseMissing(description: "\(file) does not exist.")
        }

        let bytes = (NexusEngine.fileSize(URL(filePath: file)) ?? 0) + (NexusEngine.fileSize(URL(filePath: "\(file)-wal")) ?? 0)
        return DatabaseMeasure(bytes: bytes, diskBytes: bytes, tables: 0)
    }

    func hasChanged(since date: Date, content: PointContent) async throws -> Bool {
        FileTime.newest(of: [file, "\(file)-wal"]).map { $0 > date } ?? true
    }

    func createEmpty() async throws {
        try await Self.inBackground {
            try SQLiteFile(path: file).createEmpty()
        }
    }

    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent {
        let target = folder.appending(path: Self.pointFile).path(percentEncoded: false)
        try await clone(to: target)
        return PointContent(file: Self.pointFile, serverVersion: String(cString: sqlite3_libversion()))
    }

    private func clone(to target: String) async throws {
        try await Self.inBackground {
            try SQLiteFile(path: file).whileLocked {
                try Self.copy(file, to: target)
            }
        }
    }

    private static func copy(_ source: String, to target: String) throws {
        try FileClone.clone(source, to: target)

        if FileManager.default.fileExists(atPath: "\(source)-wal") {
            try FileClone.clone("\(source)-wal", to: "\(target)-wal")
        }
    }

    // The calls of SQLite block their thread.
    private static func inBackground(_ work: @escaping @Sendable () throws -> Void) async throws {
        let running = Task.detached(operation: work)

        try await withTaskCancellationHandler {
            try await running.value
        } onCancel: {
            running.cancel()
        }
    }

    // A clone in the place of the file would leave a program that has it open with the file that is
    // gone. So SQLite writes the pages of the point into the file of the site.
    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        try await withClone(of: content, in: folder, name: "restore-\(id)") { source in
            guard try await !isDamaged(source) else {
                throw RestorePointDamaged()
            }

            try await write(source, into: file, progress: progress)
            return PointReturn()
        }
    }

    // SQLite writes into the file that it reads from, because it ends a -wal file. So the work uses a
    // clone, and the point stays as it is.
    private func withClone<Value>(of content: PointContent, in folder: URL, name: String, _ work: (String) async throws -> Value) async throws -> Value {
        let point = folder.appending(path: content.file ?? Self.pointFile).path(percentEncoded: false)
        let place = folder.appending(path: name, directoryHint: .isDirectory)

        guard FileManager.default.fileExists(atPath: point) else {
            throw RestorePointDamaged()
        }

        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: place) }

        let source = place.appending(path: Self.pointFile).path(percentEncoded: false)
        try Self.copy(point, to: source)
        try await Self.inBackground { Self.readAll(source) }
        return try await work(source)
    }

    // SQLite reads a file in pieces of 4 KB, and nothing of a new clone is in memory. On a busy disk the
    // check of 130 MB took a minute that way. One read in large pieces before it takes 0.1 s.
    private static func readAll(_ path: String) {
        let mostBytes = Int64(ProcessInfo.processInfo.physicalMemory / 4)

        guard let size = NexusEngine.fileSize(URL(filePath: path)), size <= mostBytes, let handle = FileHandle(forReadingAtPath: path) else {
            return
        }

        defer { try? handle.close() }

        while !Task.isCancelled, let read = autoreleasepool(invoking: { (try? handle.read(upToCount: 8 << 20))?.count }), read > 0 {}
    }

    // quick_check also names each row that breaks a rule of its table, and the site can have had such a
    // row before the save. It also stops at an extension that only the application has. So only an
    // error in the structure of the file counts.
    private func isDamaged(_ path: String) async throws -> Bool {
        do {
            let check = Command(executable: Self.sqlite, arguments: ["-batch", "-init", "/dev/null", path, "PRAGMA quick_check(1);"])
            return try await CommandRunner.run(check).trimmed.contains("*** in database")
        } catch CommandError.failed(_, _, let output) {
            return output.contains("disk image is malformed") || output.contains("file is not a database")
        }
    }

    private func write(_ source: String, into target: String, progress: TaskProgress) async throws {
        let total = Double(NexusEngine.fileSize(URL(filePath: source)) ?? 0)
        progress.start(total: Int64(total))

        try await Self.inBackground {
            try SQLiteFile(path: target).replaceContent(with: source) { part in
                progress.update { $0.completed = Int64(total * part) }
            }
        }
    }

    // One file without a -wal file next to it. A copy of the pages of the site itself never ends while a
    // program writes all the time, so it reads a clone.
    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        let work = FileManager.default.temporaryDirectory.appending(path: "nexus-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }

        let source = work.appending(path: Self.pointFile).path(percentEncoded: false)
        try await clone(to: source)
        try await export(source, to: file, progress: progress)
        return PointExport()
    }

    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        try await withClone(of: content, in: folder, name: "export-\(UUID().uuidString)") { source in
            try await export(source, to: file, progress: progress)
            return PointExport()
        }
    }

    private func export(_ source: String, to file: URL, progress: TaskProgress) async throws {
        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        try? FileManager.default.removeItem(at: partial)
        try await write(source, into: partial.path(percentEncoded: false), progress: progress)
        try DumpFile.place(partial, at: file)
    }
}
