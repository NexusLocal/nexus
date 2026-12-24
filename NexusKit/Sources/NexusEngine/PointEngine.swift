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
    func measure() async throws -> DatabaseMeasure

    // Writes the state of the database into this folder. progress counts the bytes of
    // DatabaseMeasure.bytes. id is free for a helper database.
    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent

    // Gives the database the state of the point. The database keeps its old data until the end, and an
    // error changes nothing. journal is a folder that survives a stop of nexusd. The engine puts a
    // note there before a change that it must finish later, and removes it at the end.
    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn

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

extension PointEngine {
    var keepsOldState: Bool { false }

    func remove(_ content: PointContent) async throws {}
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
