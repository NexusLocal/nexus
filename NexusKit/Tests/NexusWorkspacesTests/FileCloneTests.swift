import Foundation
import NexusCore
import NexusSupervisor
import Testing
@testable import NexusWorkspaces

struct FileCloneTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-clone-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aCloneHasTheSameContentAndChangesAloneFromThere() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "main.sqlite")
        let target = root.appending(path: "new/folder/main.sqlite")
        try Data("the data".utf8).write(to: source)

        try FileClone.clone(source.path(percentEncoded: false), to: target.path(percentEncoded: false))
        try Data("changed".utf8).write(to: target)

        #expect(try String(contentsOf: source, encoding: .utf8) == "the data")
        #expect(try String(contentsOf: target, encoding: .utf8) == "changed")
    }

    @Test(arguments: [true, false])
    func aCloneOfAFolderHasEachEntryAndKeepsItsLinksAsLinks(inPieces: Bool) throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let source = root.appending(path: "node_modules", directoryHint: .isDirectory)
        let target = root.appending(path: "fix/node_modules", directoryHint: .isDirectory)
        try manager.createDirectory(at: source.appending(path: ".pnpm/vite@7/node_modules/vite"), withIntermediateDirectories: true)
        try Data("vite".utf8).write(to: source.appending(path: ".pnpm/vite@7/node_modules/vite/index.js"))
        try Data("{}".utf8).write(to: source.appending(path: ".modules.yaml"))
        try manager.createSymbolicLink(atPath: source.appending(path: "vite").path(percentEncoded: false), withDestinationPath: ".pnpm/vite@7/node_modules/vite")
        try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: source.path(percentEncoded: false))

        try FileClone.clone(source.path(percentEncoded: false), to: target.path(percentEncoded: false), inPieces: inPieces)

        let cloned = target.path(percentEncoded: false)

        #expect(try manager.contentsOfDirectory(atPath: cloned).sorted() == [".modules.yaml", ".pnpm", "vite"])
        #expect(try manager.destinationOfSymbolicLink(atPath: "\(cloned)/vite") == ".pnpm/vite@7/node_modules/vite")
        #expect(try String(contentsOfFile: "\(cloned)/vite/index.js", encoding: .utf8) == "vite")
        #expect(try manager.attributesOfItem(atPath: cloned)[.posixPermissions] as? Int == 0o750)
    }

    private func sqlite(_ file: String, _ commands: String...) async throws -> String {
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/sqlite3"), arguments: [file] + commands)).trimmed
    }

    @Test func aBackupHoldsTheLastChangesAndKeepsTheWriteAheadFileOfTheSource() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "main.sqlite").path(percentEncoded: false)
        let target = root.appending(path: #"it's "a" \ folder/main.sqlite"#).path(percentEncoded: false)
        _ = try await sqlite(source, ".dbconfig no_ckpt_on_close on", "PRAGMA journal_mode=WAL;", "CREATE TABLE orders(id);", "INSERT INTO orders VALUES (1);")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source)
        let writeAheadFile = try Data(contentsOf: URL(filePath: "\(source)-wal"))

        try await FileClone.backUpSQLiteFile(source, to: target, readOnly: true)

        let attributes = try FileManager.default.attributesOfItem(atPath: target)

        #expect(try await sqlite(target, "SELECT COUNT(*) FROM orders;") == "1")
        #expect(try Data(contentsOf: URL(filePath: "\(source)-wal")) == writeAheadFile)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test func aBackupThatFailsLeavesNoFile() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "main.sqlite")
        let target = root.appending(path: "new/main.sqlite")
        try Data("no database".utf8).write(to: source)

        await #expect(throws: FileCloneError.self) {
            try await FileClone.backUpSQLiteFile(source.path(percentEncoded: false), to: target.path(percentEncoded: false), readOnly: true)
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path(percentEncoded: false)).isEmpty)
    }

    @Test func aFolderCloneHoldsItsFiles() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "vendor", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source.appending(path: "a"), withIntermediateDirectories: true)
        try Data("file".utf8).write(to: source.appending(path: "a/file.php"))

        try FileClone.clone(source.path(percentEncoded: false), to: root.appending(path: "copy/vendor").path(percentEncoded: false))

        #expect(try String(contentsOf: root.appending(path: "copy/vendor/a/file.php"), encoding: .utf8) == "file")
    }

    private func setOld(_ path: String) {
        let old = timespec(tv_sec: Int(Date().timeIntervalSince1970) - 3600, tv_nsec: 0)

        _ = utimensat(AT_FDCWD, path, [old, old], AT_SYMLINK_NOFOLLOW)
    }

    private func vendorWithOldTimes(in root: URL) throws -> URL {
        let source = root.appending(path: "vendor", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source.appending(path: "laravel/framework/src/Illuminate"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appending(path: "bin"), withIntermediateDirectories: true)
        try Data("<?php".utf8).write(to: source.appending(path: "laravel/framework/src/Illuminate/Foundation.php"))
        try Data("{}".utf8).write(to: source.appending(path: "laravel/framework/composer.json"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "bin/pest").path(percentEncoded: false), withDestinationPath: "../laravel/framework/composer.json")

        let items = FileManager.default.enumerator(at: source, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []

        for item in items + [source] {
            setOld(item.path(percentEncoded: false))
        }

        return source
    }

    @Test func aFolderCloneKeepsTheTimesOfItsFoldersSoItIsNoWriteOfAnotherProgram() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try vendorWithOldTimes(in: root)
        let target = root.appending(path: "worktree/vendor").path(percentEncoded: false)

        try FileClone.clone(source.path(percentEncoded: false), to: target)

        let last = try #require(FolderActivity.lastChange(in: [target]))
        #expect(last == FolderActivity.lastChange(in: [source.path(percentEncoded: false)]))
        #expect(Date().timeIntervalSince(last) > 3000)
    }

    @Test func aLinkAndAFolderThatChangeBeforeTheCloneGetsItsNameKeepTheTimesOfTheSource() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try vendorWithOldTimes(in: root)
        let target = root.appending(path: "worktree/vendor").path(percentEncoded: false)

        try FileClone.clone(source.path(percentEncoded: false), to: target) { clone in
            try FileManager.default.removeItem(atPath: "\(clone)/bin/pest")
            try FileManager.default.createSymbolicLink(atPath: "\(clone)/bin/pest", withDestinationPath: "../laravel/framework/src")
            try FileManager.default.removeItem(atPath: "\(clone)/laravel/framework/composer.json")
        }

        let last = try #require(FolderActivity.lastChange(in: [target]))
        #expect(Date().timeIntervalSince(last) > 3000)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(target)/bin/pest") == "../laravel/framework/src")
    }

    @Test func aWriteAfterTheCloneIsAChange() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try vendorWithOldTimes(in: root)
        let target = root.appending(path: "worktree/vendor").path(percentEncoded: false)

        try FileClone.clone(source.path(percentEncoded: false), to: target)
        try Data("{}".utf8).write(to: URL(filePath: "\(target)/laravel/new.json"))

        let last = try #require(FolderActivity.lastChange(in: [target]))
        #expect(Date().timeIntervalSince(last) < 60)
    }

    @Test func aMissingFileGivesAnErrorAndNoFileAtTheTarget() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: FileCloneError.self) {
            try FileClone.clone(root.appending(path: "none").path(percentEncoded: false), to: root.appending(path: "copy").path(percentEncoded: false))
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)).isEmpty)
    }

    @Test func thePartOfACloneIsOutsideTheWorktreeAndOnTheDiskOfTheTarget() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "worktree/vendor").path(percentEncoded: false)

        let part = try FileClone.partPath(of: target)
        defer { try? FileManager.default.removeItem(atPath: (part as NSString).deletingLastPathComponent) }

        let volume = { (path: String) in try URL(filePath: path).resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject }

        #expect(!RealPath.contains(RealPath.of(root), RealPath.of(URL(filePath: (part as NSString).deletingLastPathComponent))))
        #expect(try volume((part as NSString).deletingLastPathComponent) == volume(root.path(percentEncoded: false)))
    }

    @Test func aCloneLeavesNoPartInItsTemporaryFolder() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "main.sqlite")
        try Data("the data".utf8).write(to: source)

        try FileClone.clone(source.path(percentEncoded: false), to: root.appending(path: "copy/main.sqlite").path(percentEncoded: false))

        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "copy").path(percentEncoded: false)) == ["main.sqlite"])
    }

    @Test func aTargetThatAnotherProgramMakesDuringTheCloneStaysAndGivesItsOwnError() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "vendor", directoryHint: .isDirectory)
        let target = root.appending(path: "worktree/vendor", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("main".utf8).write(to: source.appending(path: "autoload.php"))
        var part = ""

        #expect(throws: FileCloneError.targetExists(path: target.path(percentEncoded: false))) {
            try FileClone.clone(source.path(percentEncoded: false), to: target.path(percentEncoded: false)) { clone in
                part = clone
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                try Data("other".utf8).write(to: target.appending(path: "autoload.php"))
            }
        }

        #expect(try String(contentsOf: target.appending(path: "autoload.php"), encoding: .utf8) == "other")
        #expect(!FileManager.default.fileExists(atPath: (part as NSString).deletingLastPathComponent))
    }
}
