import Foundation
import NexusCore
import NexusIPC
import NexusRuntime

// What Nexus keeps of a restore point, in point.json next to its data.
struct RestorePointRecord: Codable, Sendable, Equatable {
    let id: String
    let number: Int
    var name: String
    let target: RestorePointTarget
    // nil for a file of SQLite.
    let kind: DatabaseKind?
    let reason: RestorePointReason
    var site: String?
    var workspace: String?
    let saved: Date
    // The user saved it or chose "Keep until I remove it".
    var stays: Bool
    // When its workspace went away. The days of the point count from then.
    var workspaceGone: Date?
    var content: PointContent?
    var bytes: Int64?
    var databaseBytes: Int64?
    // The clone of the data folder of the server, while Nexus makes the file from it.
    var clone: String?
    var failure: String?

    var isWriting: Bool { content == nil && failure == nil }

    // nil when it stays until the user removes it.
    func end(days: Int) -> Date? {
        stays ? nil : (workspaceGone ?? saved).addingTimeInterval(Double(days) * 86_400)
    }
}

// The folder of the restore points. Each point has its own folder with point.json and its data. A
// folder without point.json is a save that did not end.
struct RestorePointStore: Sendable {
    static let recordFile = "point.json"
    private static let deletingExtension = "deleting"

    let root: URL

    func folder(_ id: String) -> URL {
        root.appending(path: id, directoryHint: .isDirectory)
    }

    func createFolder(_ id: String) throws -> URL {
        let folder = folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    func write(_ record: RestorePointRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: folder(record.id).appending(path: Self.recordFile), options: .atomic)
    }

    func records() -> [RestorePointRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []

        return folders.compactMap { folder in
            (try? Data(contentsOf: folder.appending(path: Self.recordFile))).flatMap { try? decoder.decode(RestorePointRecord.self, from: $0) }
        }
    }

    // A folder can hold many gigabytes. So it first gets another name, and the delete then runs
    // outside the caller.
    func remove(_ id: String) {
        let deleting = root.appending(path: "\(id).\(Self.deletingExtension)", directoryHint: .isDirectory)

        guard (try? FileManager.default.moveItem(at: folder(id), to: deleting)) != nil else {
            return
        }

        Task.detached {
            try? FileManager.default.removeItem(at: deleting)
        }
    }

    // The folders of a delete or a save that a stop of nexusd ended. A folder with a point.json that
    // this version cannot read stays.
    func removeLeftovers() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let leftovers = folders.filter { folder in
            folder.pathExtension == Self.deletingExtension
                || UUID(uuidString: folder.lastPathComponent) != nil && !FileManager.default.fileExists(atPath: folder.appending(path: Self.recordFile).path(percentEncoded: false))
        }

        Task.detached {
            leftovers.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    static func size(of folder: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []

        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }
}
