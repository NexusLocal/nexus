import Foundation
import NexusRuntime
import SQLite3

// The work on a file of SQLite that other programs use at the same time.
struct SQLiteFile {
    // How long Nexus waits for the write lock.
    static let lockSeconds = 15
    private static let pagesInStep: Int32 = 4096

    let path: String

    private var name: String { (path as NSString).lastPathComponent }

    // No program writes to the file during work.
    func whileLocked(_ work: () throws -> Void) throws {
        try open(path, flags: SQLITE_OPEN_READWRITE) { database in
            try check(whenFree { sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) }, of: database)
            defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }

            try work()
        }
    }

    // A new file without tables. SQLite gives it its first page at the first write.
    func createEmpty() throws {
        try open(path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { _ in }
    }

    // Writes the pages of source into this file, in one transaction. A program that has this file open
    // then sees the new rows, and an error or a stop changes nothing. progress gets the part that is
    // done.
    func replaceContent(with source: String, progress: (Double) -> Void = { _ in }) throws {
        try open(source, flags: SQLITE_OPEN_READWRITE) { from in
            try open(path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { to in
                guard let copy = sqlite3_backup_init(to, "main", from, "main") else {
                    return try check(sqlite3_errcode(to), of: to)
                }

                var result = SQLITE_OK

                while result == SQLITE_OK, !Task.isCancelled {
                    result = whenFree { sqlite3_backup_step(copy, Self.pagesInStep) }

                    let pages = Double(sqlite3_backup_pagecount(copy))
                    progress(pages > 0 ? 1 - Double(sqlite3_backup_remaining(copy)) / pages : 1)
                }

                let end = sqlite3_backup_finish(copy)

                guard result == SQLITE_DONE else {
                    try Task.checkCancellation()
                    return try check(result == SQLITE_OK ? end : result, of: to)
                }

                try check(end, of: to)
            }
        }
    }

    // SQLite itself waits longer after each try, up to 0.1 s. A program that writes all the time leaves
    // only short moments, and those waits often miss them.
    private func whenFree(_ step: () -> Int32) -> Int32 {
        let end = ContinuousClock.now + .seconds(Self.lockSeconds)
        var result = step()

        while result == SQLITE_BUSY || result == SQLITE_LOCKED, ContinuousClock.now < end, !Task.isCancelled {
            usleep(1000)
            result = step()
        }

        return result
    }

    private func open(_ file: String, flags: Int32, _ work: (OpaquePointer) throws -> Void) throws {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(file, &opened, flags, nil)
        defer { sqlite3_close(opened) }

        guard result == SQLITE_OK, let database = opened else {
            throw RuntimeError.unsupported("Nexus cannot open \(name): \(Self.reason(opened, result)).")
        }

        try work(database)
    }

    private func check(_ result: Int32, of database: OpaquePointer) throws {
        guard result != SQLITE_OK else {
            return
        }

        try Task.checkCancellation()

        guard result != SQLITE_BUSY, result != SQLITE_LOCKED else {
            throw RuntimeError.unsupported("A program writes to \(name) all the time, so Nexus could not lock it. Stop that program, for example a queue worker, and try again.")
        }

        throw RuntimeError.unsupported("Nexus cannot use \(name): \(Self.reason(database, result)).")
    }

    private static func reason(_ database: OpaquePointer?, _ result: Int32) -> String {
        guard let database, sqlite3_errcode(database) == result else {
            return String(cString: sqlite3_errstr(result))
        }

        return String(cString: sqlite3_errmsg(database))
    }
}
