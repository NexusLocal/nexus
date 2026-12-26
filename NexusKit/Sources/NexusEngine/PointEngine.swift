import Foundation
import NexusCore
import NexusIPC
import NexusRuntime

struct DatabaseMeasure: Sendable, Equatable {
    // The size of the data without the indexes, about the size of a dump in text.
    let bytes: Int64
    // The size on the disk, with the indexes.
    let diskBytes: Int64
    let tables: Int
}

// What each kind of database does for a restore point and an export. An engine works on one database
// of one server that runs, or on one file of SQLite.
protocol PointEngine: Sendable {
    // Throws PointDatabaseMissing when the database does not exist.
    func measure() async throws -> DatabaseMeasure

    // Makes the database again after it is gone, for example with wp db drop. The way back then takes
    // the same steps as always.
    func createEmpty() async throws

    // For the save of each day. An answer of true without a change only costs one more restore point.
    func hasChanged(since date: Date, content: PointContent) async throws -> Bool

    // Writes the state of the database into this folder. progress counts the bytes of
    // DatabaseMeasure.bytes. id is free for a helper database.
    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent

    // Gives the database the state of the point. The database keeps its old data until the end. journal
    // is a folder that survives a stop of nexusd. The engine puts a note there before a change that
    // recover must know about. After an error, the caller calls recover.
    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn

    // Ends a way back or a save that an error, a stop of nexusd or a stop of the server ended in the
    // middle. id and journal are the ones of that work. nil: the database has its old state. Else it
    // has the state of the point, and the answer is the one of goBack.
    func recover(from journal: URL, id: String) async throws -> PointReturn?

    // The server stopped since then, also when it runs again already. nexusd then starts it normally
    // before recover, because MySQL and MariaDB need that.
    func hasStopped(since begin: ContinuousClock.Instant) async -> Bool

    // The way back keeps the old database as a restore point. Nothing that the site wrote during the
    // way back is lost then. The other engines need a save before it.
    var keepsOldState: Bool { get }

    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport

    // An export of a restore point and not of the database of now.
    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport

    // Removes what the point has outside its folder.
    func remove(_ content: PointContent) async throws
}

struct PointExport: Sendable, Equatable {
    var notice: String?
    var loadCommand: String?
}

struct PointReturn: Sendable, Equatable {
    // What does not work after the way back, for example a view.
    var problem: String?
    // The state before the way back, from an engine that keeps it.
    var undo: PointContent?
}

// The way back or the import is neither complete nor undone, because the server went away during the last
// steps or refused them.
struct SwapInterrupted: Error, CustomStringConvertible {
    let serverStopped: Bool
    let reason: String

    var description: String {
        serverStopped
            ? "The database server stopped before Nexus was done. Nexus completes or undoes this when the server runs again. \(reason)"
            : "The database server refused the last steps. Nexus starts the server again and then completes or undoes this. \(reason)"
    }
}

extension PointEngine {
    var keepsOldState: Bool { false }

    func remove(_ content: PointContent) async throws {}

    func recover(from journal: URL, id: String) async throws -> PointReturn? { nil }

    func hasStopped(since begin: ContinuousClock.Instant) async -> Bool { false }

    func goBackOrRecover(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        try await orRecover(id: id, journal: journal) {
            try await goBack(to: content, in: folder, id: id, journal: journal, progress: progress)
        }
    }

    // After an error, the database has its old state or the new one, and never a part of both.
    func orRecover(id: String, journal: URL, _ work: () async throws -> PointReturn) async throws -> PointReturn {
        let begin = ContinuousClock.now

        do {
            return try await work()
        } catch {
            guard await !Task(operation: { await hasStopped(since: begin) }).value else {
                throw SwapInterrupted(serverStopped: true, reason: ErrorText.plain(error))
            }

            // A stopped task stops each program that it starts. So the recovery has a task of its own.
            switch await Task(operation: { try await recover(from: journal, id: id) }).result {
            case .success(let result?):
                return result
            case .success(nil):
                throw error
            case .failure(let refusal):
                throw SwapInterrupted(serverStopped: false, reason: ErrorText.plain(refusal))
            }
        }
    }
}

extension TaskProgress {
    // Counts the bytes that an engine reads or writes, up to the total.
    func count(_ bytes: Int) {
        update { $0.completed += Int64(bytes) }
    }

    func start(total: Int64?, tables: Int? = nil) {
        update { values in
            values.completed = 0
            values.total = total
            values.table = nil
            values.tableNumber = nil
            values.tableCount = tables
        }
    }
}
