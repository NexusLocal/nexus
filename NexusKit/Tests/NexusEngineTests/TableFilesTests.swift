import Foundation
import Synchronization
import Testing
@testable import NexusEngine

struct TableFilesTests {
    private func dataFolder(tables: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "table-files-\(UUID().uuidString)", directoryHint: .isDirectory)

        for database in ["shop", "test_1"] {
            try FileManager.default.createDirectory(at: folder.appending(path: database), withIntermediateDirectories: true)

            for table in 0 ..< tables {
                try Data(count: 114_688).write(to: folder.appending(path: "\(database)/table\(table).ibd"))
            }
        }

        try Data(count: 1024).write(to: folder.appending(path: "mysql.ibd"))
        try Data(count: 1024).write(to: folder.appending(path: "ibdata1"))
        try Data(count: 1024).write(to: folder.appending(path: "shop/table0.frm"))

        return folder
    }

    @Test func theReadTakesEachTableFileOfEachDatabaseOneTime() async throws {
        let folder = try dataFolder(tables: 25)
        defer { try? FileManager.default.removeItem(at: folder) }

        let count = await TableFiles.readFirstPages(in: folder.path(percentEncoded: false)) { false }

        #expect(count == 51)
    }

    @Test func aTableFileThatNexusCannotReadDoesNotStopTheRead() async throws {
        let folder = try dataFolder(tables: 2)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.appending(path: "shop/table1.ibd").path(percentEncoded: false))

        let count = await TableFiles.readFirstPages(in: folder.path(percentEncoded: false)) { false }

        #expect(count == 4)
    }

    @Test func theReadEndsWhenTheSetupStops() async throws {
        let folder = try dataFolder(tables: 50)
        defer { try? FileManager.default.removeItem(at: folder) }
        let checks = Atomic(0)

        let count = await TableFiles.readFirstPages(in: folder.path(percentEncoded: false)) {
            checks.add(1, ordering: .relaxed).newValue > 10
        }

        #expect(count == 10)
    }

    @Test func aFolderThatIsGoneGivesNoFiles() async {
        let count = await TableFiles.readFirstPages(in: "/tmp/nexus-tests-none/\(UUID().uuidString)") { false }

        #expect(count == 0)
    }
}
