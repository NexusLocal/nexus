import Foundation
import Testing
@testable import NexusWorkspaces

struct FolderWalkTests {
    private func folder() throws -> URL {
        let root = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory).appending(path: "walk-\(UUID().uuidString)", directoryHint: .isDirectory)
        let manager = FileManager.default

        try manager.createDirectory(at: root.appending(path: "a/b/c/d"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appending(path: "top.php"))
        try Data("2".utf8).write(to: root.appending(path: ".hidden"))
        try Data("3".utf8).write(to: root.appending(path: "a/b/c/d/deep.php"))
        try manager.createSymbolicLink(atPath: root.appending(path: "a/link").path(percentEncoded: false), withDestinationPath: "b")
        try manager.createSymbolicLink(atPath: root.appending(path: "a/b/broken").path(percentEncoded: false), withDestinationPath: "/nowhere")

        return root
    }

    private func items(in root: URL, maxDepth: Int = .max) -> [String: (kind: FolderWalk.Kind, depth: Int)] {
        var found: [String: (kind: FolderWalk.Kind, depth: Int)] = [:]

        FolderWalk.walk(root.path(percentEncoded: false).trimmingSuffix("/"), maxDepth: maxDepth) { path, kind, depth in
            found[path] = (kind, depth)
        }

        return found
    }

    @Test func aWalkGivesEachItemWithItsKindAndDepthAndDoesNotFollowALink() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let found = items(in: root)

        #expect(Set(found.keys) == ["top.php", ".hidden", "a", "a/link", "a/b", "a/b/broken", "a/b/c", "a/b/c/d", "a/b/c/d/deep.php"])
        #expect(found["a"]?.kind == .folder)
        #expect(found["a/link"]?.kind == .link)
        #expect(found["a/b/broken"]?.kind == .link)
        #expect(found["top.php"]?.kind == .other)
        #expect(found["top.php"]?.depth == 1)
        #expect(found["a/b/c/d/deep.php"]?.depth == 5)
    }

    @Test func aWalkWithADepthVisitsTheItemsOfThatDepthButNotTheirContent() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(Set(items(in: root, maxDepth: 3).keys) == ["top.php", ".hidden", "a", "a/link", "a/b", "a/b/broken", "a/b/c"])
    }

    @Test func aWalkForLinksGivesOnlyTheLinksAndStillGoesIntoEachFolder() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var found: [String] = []

        FolderWalk.walk(root.path(percentEncoded: false).trimmingSuffix("/"), kinds: [.link]) { path, kind, _ in
            #expect(kind == .link)
            found.append(path)
        }

        #expect(Set(found) == ["a/link", "a/b/broken"])
    }

    @Test func aFolderThatDoesNotExistGivesNoItem() {
        #expect(items(in: URL(filePath: "/nowhere/at/all", directoryHint: .isDirectory)).isEmpty)
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
