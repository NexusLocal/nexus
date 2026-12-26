import Darwin
import Foundation
import NexusCore
import NexusRuntime
import zlib

// The .daf archive of Duplicator: text tags with the content of the files between them
// (docs/research-more-backups.md, 2.5). A file has parts of at most 1 MB, each with its own checksum. The
// archive has no list of its files, so Nexus reads each header.
struct DupArchive: Sendable {
    struct Entry: Sendable, Equatable {
        // A folder ends with /.
        let path: String
        let size: Int64
        let date: Date?
        let mode: mode_t?
        let isCompressed: Bool
        let isEncrypted: Bool
        // The place of the first part.
        let offset: Int64
    }

    static let damaged = RuntimeError.unsupported(DuplicatorBackup.damaged)
    // Duplicator writes parts of at most 1 MB. The limit keeps a damaged number from taking the memory.
    private static let largestPart: Int64 = 64 << 20

    let source: URL
    let version: String
    let entries: [Entry]

    var isEncrypted: Bool {
        entries.contains(where: \.isEncrypted)
    }

    init(_ source: URL) throws {
        let file = try DupArchiveFile(source)
        try file.expect("<A>")
        version = try file.value("V")
        let hasOwnFlags = !VersionLine.isOlder(version, than: "5.0.0")

        if hasOwnFlags {
            _ = try file.flags()
            _ = try file.value("P", limit: 4096)
        }

        let isCompressed = hasOwnFlags ? false : try file.value("C") == "true"
        try file.expect("</A>")
        var entries: [Entry] = []

        while !file.isAtEnd {
            try Task.checkCancellation()

            if file.has("<D>") {
                let date = try file.date()
                let mode = try file.mode()
                let path = try file.path()
                try file.expect("</D>")
                entries.append(Entry(path: path.hasSuffix("/") ? path : path + "/", size: 0, date: date, mode: mode, isCompressed: false, isEncrypted: false, offset: file.offset))
                continue
            }

            try file.expect("<F>")
            let size = try file.number("FS")
            let date = try file.date()
            let mode = try file.mode()
            let flags = hasOwnFlags ? try file.flags() : 0
            _ = try file.value("HA")
            let path = try file.path()
            try file.expect("</F>")

            entries.append(Entry(path: path, size: size, date: date, mode: mode, isCompressed: hasOwnFlags ? flags & 1 != 0 : isCompressed, isEncrypted: flags & 2 != 0, offset: file.offset))
            var left = size

            while left > 0 {
                let part = try Self.part(file, left: left)
                try file.skip(part.stored)
                left -= part.size
            }
        }

        self.source = source
        self.entries = entries
    }

    private static func part(_ file: DupArchiveFile, left: Int64) throws -> (size: Int64, stored: Int64, checksum: UInt) {
        try file.expect("<G>")
        let size = try file.number("OS")
        let stored = try file.number("SS")
        let checksum = UInt(try file.value("HA"), radix: 16)
        try file.expect("</G>")

        guard let checksum, size > 0, size <= left, stored > 0, size <= largestPart, stored <= largestPart else {
            throw damaged
        }

        return (size, stored, checksum)
    }

    // The original bytes of one file, part by part. handle returns false when it has what it needs.
    func read(_ entry: Entry, password: String?, _ handle: (Data) throws -> Bool) throws {
        try read(entry, from: DupArchiveFile(source), key: password.map { BackupCipher.dupArchiveKey(password: $0, version: version) }, handle)
    }

    private func read(_ entry: Entry, from file: DupArchiveFile, key: Data?, _ handle: (Data) throws -> Bool) throws {
        // Before 5.0.0 the checksum is the one of the stored bytes.
        let checksOriginal = !VersionLine.isOlder(version, than: "5.0.0")
        file.offset = entry.offset
        var left = entry.size

        while left > 0 {
            try Task.checkCancellation()
            let part = try Self.part(file, left: left)
            var data = try file.data(Int(part.stored))
            let stored = checksOriginal ? nil : Self.checksum(data)

            if entry.isEncrypted {
                guard let plain = key.flatMap({ BackupCipher.decrypt(data, key: $0) }) else {
                    throw Self.damaged
                }

                data = plain
            }

            if entry.isCompressed {
                guard let plain = Inflate.bytes(of: data, format: .raw, size: Int(part.size)) else {
                    throw Self.damaged
                }

                data = plain
            }

            guard data.count == part.size, stored ?? Self.checksum(data) == part.checksum else {
                throw Self.damaged
            }

            left -= part.size

            guard try handle(data) else {
                return
            }
        }
    }

    // The checksum shows a wrong password. An archive without a file with a password needs none.
    func isPassword(_ password: String, of path: String) -> Bool {
        guard let entry = entries.first(where: { $0.path == path }) else {
            return false
        }

        return (try? read(entry, password: password) { _ in false }) != nil
    }

    // Each file goes to its place in the folder. A stop reaches it at its next part.
    func extract(to folder: URL, password: String?, skipping skipped: (String) -> Bool) throws {
        let file = try DupArchiveFile(source)
        let key = password.map { BackupCipher.dupArchiveKey(password: $0, version: version) }
        var madeFolders: Set<String> = []

        func makeFolder(_ target: URL) throws {
            if madeFolders.insert(target.path(percentEncoded: false)).inserted {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }
        }

        for entry in entries where !skipped(entry.path) {
            try Task.checkCancellation()

            guard BackupLayout.isSafe(entry.path) else {
                throw RuntimeError.unsupported("The backup has a file outside its folder: \(entry.path)")
            }

            let target = folder.appending(path: entry.path)

            guard !entry.path.hasSuffix("/") else {
                try makeFolder(target)
                continue
            }

            try makeFolder(target.deletingLastPathComponent())
            let path = target.path(percentEncoded: false)

            guard FileManager.default.createFile(atPath: path, contents: nil) else {
                throw RuntimeError.unsupported("Nexus cannot write \(path).")
            }

            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }

            try read(entry, from: file, key: key) { part in
                try output.write(contentsOf: part)
                return true
            }

            Self.setAttributes(of: entry, on: output.fileDescriptor)
        }
    }

    // A file of a live site can be read only. Nexus changes and removes files of the copy, so the user
    // keeps the right to write.
    private static func setAttributes(of entry: Entry, on descriptor: Int32) {
        if let mode = entry.mode {
            fchmod(descriptor, mode & 0o777 | 0o600)
        }

        if let seconds = entry.date?.timeIntervalSince1970 {
            let time = timeval(tv_sec: Int(seconds), tv_usec: 0)
            _ = futimes(descriptor, [time, time])
        }
    }

    private static func checksum(_ data: Data) -> UInt {
        data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
    }
}

// Reads the tags at an offset of the archive. It reads small pieces with pread and maps no file in memory,
// because an archive on a disk that goes away then gives an error and not a crash.
private final class DupArchiveFile {
    private static let windowSize = 16 << 10

    private let file: FileHandle
    private let size: Int64
    private var window: [UInt8] = []
    private var windowStart: Int64 = 0
    var offset: Int64 = 0

    init(_ source: URL) throws {
        file = try FileHandle(forReadingFrom: source)
        size = Int64(try file.seekToEnd())
    }

    deinit {
        try? file.close()
    }

    var isAtEnd: Bool {
        offset >= size
    }

    // Moves behind the text when it is at the offset.
    func has(_ text: String) -> Bool {
        let expected = Array(text.utf8)

        guard let found = try? bytes(expected.count), found.elementsEqual(expected) else {
            return false
        }

        offset += Int64(expected.count)
        return true
    }

    func expect(_ text: String) throws {
        guard has(text) else {
            throw DupArchive.damaged
        }
    }

    // The text up to the end tag. The names, the numbers and the checksums are short.
    func value(_ tag: String, limit: Int = 64) throws -> String {
        try expect("<\(tag)>")
        let end = Array("</\(tag)>".utf8)
        let found = try bytes(Int(min(Int64(limit + end.count), size - offset)))

        guard let length = (found.startIndex..<found.endIndex).first(where: { found[$0...].starts(with: end) }).map({ $0 - found.startIndex }) else {
            throw DupArchive.damaged
        }

        let text = String(decoding: found.prefix(length), as: UTF8.self)
        offset += Int64(length + end.count)
        return text
    }

    func number(_ tag: String) throws -> Int64 {
        guard let number = Int64(try value(tag)), number >= 0 else {
            throw DupArchive.damaged
        }

        return number
    }

    func date() throws -> Date? {
        TimeInterval(try value("MT")).map { Date(timeIntervalSince1970: $0) }
    }

    func mode() throws -> mode_t? {
        mode_t(try value("P"), radix: 8)
    }

    // Two bytes and not a text, with the low byte first.
    func flags() throws -> Int {
        try expect("<X>")
        let found = Array(try bytes(2))
        offset += 2
        try expect("</X>")
        return Int(found[0]) | Int(found[1]) << 8
    }

    // A path has its length before it, so it can hold each character.
    func path() throws -> String {
        let length = try number("RPL")

        guard length > 0, length <= Int64(Self.windowSize / 2) else {
            throw DupArchive.damaged
        }

        try expect("<RP>")
        let path = String(decoding: try bytes(Int(length)), as: UTF8.self)
        offset += length
        try expect("</RP>")
        return path
    }

    func skip(_ count: Int64) throws {
        guard count <= size - offset else {
            throw DupArchive.damaged
        }

        offset += count
    }

    func data(_ count: Int) throws -> Data {
        let data = Data(try read(count, at: offset))
        offset += Int64(count)
        return data
    }

    private func bytes(_ count: Int) throws -> ArraySlice<UInt8> {
        let start = Int(offset - windowStart)

        if offset >= windowStart, start + count <= window.count {
            return window[start..<start + count]
        }

        guard offset >= 0, Int64(count) <= size - offset else {
            throw DupArchive.damaged
        }

        window = try read(Int(min(Int64(max(count, Self.windowSize)), size - offset)), at: offset)
        windowStart = offset
        return window[0..<count]
    }

    private func read(_ count: Int, at start: Int64) throws -> [UInt8] {
        guard Int64(count) <= size - start else {
            throw DupArchive.damaged
        }

        var failure: Int32 = 0

        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, length in
            while length < count {
                let read = pread(file.fileDescriptor, buffer.baseAddress! + length, count - length, start + Int64(length))

                if read < 0, errno == EINTR {
                    continue
                }

                guard read > 0 else {
                    failure = read < 0 ? errno : EIO
                    return
                }

                length += read
            }
        }

        guard failure == 0 else {
            throw RuntimeError.unsupported("Nexus cannot read the backup: \(String(cString: strerror(failure)))")
        }

        return bytes
    }
}
