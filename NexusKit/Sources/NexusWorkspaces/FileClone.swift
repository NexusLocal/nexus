import Darwin
import Foundation
import NexusCore
import NexusSupervisor

public enum FileCloneError: Error, Equatable, CustomStringConvertible {
    case failed(path: String, reason: String)
    // Another program made the target while the clone ran, for example a script that prepares a
    // new worktree. Its file or folder stays.
    case targetExists(path: String)

    public var description: String {
        switch self {
        case .failed(let path, let reason):
            "Nexus cannot clone \(path): \(reason)"
        case .targetExists(let path):
            "Another program made \(path) during the clone of Nexus. Nexus keeps that one."
        }
    }
}

// An APFS clone (D46, D49). A clone takes almost no time and uses no extra disk until a file
// changes. clonefile clones a folder in one call. copyfile clones each file by itself, and that is
// much slower for a large folder. On a disk without APFS and between two disks, clonefile fails, and
// copyfile then makes a normal copy. A normal copy that fails or that a stop of nexusd ends leaves a
// part of the file. So the target gets its name only when it is complete, and a later setup does not
// take a part for the clone. The part stays out of the worktree, because git would see it there
// (D50). git worktree remove then refuses for as long as the clone takes. The part stays on the disk
// of the target, so a clone stays a clone.
public enum FileClone {
    // prepare gets the path of the part. A later setup keeps a clone with its final name, so what
    // must change in a clone changes before that name.
    public static func clone(_ source: String, to target: String, preparing prepare: (String) throws -> Void = { _ in }) throws {
        let part = try partPath(of: target)
        defer { removeFolder(of: part) }

        guard clonefile(source, part, 0) == 0 || copyfile(source, part, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)) == 0 else {
            throw FileCloneError.failed(path: source, reason: String(cString: strerror(errno)))
        }

        try prepare(part)
        keepFolderTimes(of: source, in: part)
        try move(part, to: target)
    }

    // clonefile gives each folder in a clone the time of the clone. A file keeps its time. The wait
    // for another program that writes vendor reads the times of the folders (FolderActivity).
    // Without this step that wait would count each clone of Nexus as a write (issue #24). So each
    // folder and each link that the wait reads gets the time of its source. prepare can make a link
    // again, and that link then has a new time too.
    static func keepFolderTimes(of source: String, in clone: String) {
        var info = stat()

        guard lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return
        }

        copyTime(of: source, to: clone)

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let folder = URL(filePath: source, directoryHint: .isDirectory)

        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }) else {
            return
        }

        for case let url as URL in items {
            if items.level >= FolderActivity.depth {
                items.skipDescendants()
            }

            let values = try? url.resourceValues(forKeys: keys)

            guard values?.isDirectory == true || values?.isSymbolicLink == true else {
                continue
            }

            let item = url.pathComponents.suffix(items.level).joined(separator: "/")

            copyTime(of: "\(source)/\(item)", to: "\(clone)/\(item)")
        }
    }

    // The time of a link itself, not of the file behind it.
    private static func copyTime(of source: String, to target: String) {
        var info = stat()

        guard lstat(source, &info) == 0 else {
            return
        }

        let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), info.st_mtimespec]

        _ = utimensat(AT_FDCWD, target, times, AT_SYMLINK_NOFOLLOW)
    }

    private static func move(_ part: String, to target: String) throws {
        do {
            try FileManager.default.moveItem(atPath: part, toPath: target)
        } catch CocoaError.fileWriteFileExists {
            throw FileCloneError.targetExists(path: target)
        } catch {
            throw FileCloneError.failed(path: target, reason: error.localizedDescription)
        }
    }

    // Two clones of a SQLite file and its write-ahead file are not one moment while the main site
    // writes. The backup command of sqlite3 reads one moment, and it gives one complete file. A
    // normal connection that closes last moves the write-ahead file into the main file. With
    // -readonly, sqlite3 changes nothing in the database of the main site. A file with a rollback
    // journal needs a normal connection. It waits for a write that runs, and it rolls back a write
    // that a crash ended, as the next connection of the application does.
    public static func backUpSQLiteFile(_ source: String, to target: String, readOnly: Bool) async throws {
        let manager = FileManager.default
        let part = try partPath(of: target)
        defer { removeFolder(of: part) }

        let quoted = part.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
        let arguments = ["-batch", "-init", "/dev/null"] + (readOnly ? ["-readonly"] : []) + ["-cmd", ".timeout 5000", source, ".backup \"\(quoted)\""]

        do {
            try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/sqlite3"), arguments: arguments))
        } catch {
            throw FileCloneError.failed(path: source, reason: ErrorText.plain(error))
        }

        let permissions = try manager.attributesOfItem(atPath: source)[.posixPermissions]
        try manager.setAttributes([.posixPermissions: permissions ?? 0o600], ofItemAtPath: part)
        try move(part, to: target)
    }

    // Each part gets a new temporary folder of macOS on the disk of the target.
    static func partPath(of target: String) throws -> String {
        let manager = FileManager.default
        let folder = URL(filePath: (target as NSString).deletingLastPathComponent, directoryHint: .isDirectory)

        try manager.createDirectory(at: folder, withIntermediateDirectories: true)

        return try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
            .appending(path: (target as NSString).lastPathComponent)
            .path(percentEncoded: false)
    }

    private static func removeFolder(of part: String) {
        try? FileManager.default.removeItem(atPath: (part as NSString).deletingLastPathComponent)
    }
}
