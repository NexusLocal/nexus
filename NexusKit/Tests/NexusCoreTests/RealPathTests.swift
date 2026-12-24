import Foundation
import Testing
@testable import NexusCore

struct RealPathTests {
    @Test func aFileBehindALinkHasThePathOfTheFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-real-path-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appending(path: "database.sqlite")
        let link = folder.appending(path: "link.sqlite")
        try Data().write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        let real = "\(RealPath.of(folder))/database.sqlite"

        #expect(RealPath.ofFile(link.path(percentEncoded: false)) == real)

        try FileManager.default.removeItem(at: link)
        try FileManager.default.removeItem(at: file)

        #expect(RealPath.ofFile(file.path(percentEncoded: false)) == real)
    }
}
