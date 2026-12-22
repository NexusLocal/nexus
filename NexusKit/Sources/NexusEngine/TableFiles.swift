import Darwin
import Foundation
import NexusWorkspaces
import Synchronization

// The table files of a data folder of MySQL, one .ibd file for each table. A clone is a copy of a
// running server, so the new server repairs it at its start. For that it reads the first pages of
// each table file, one file after the other. No file of a new clone is in memory, so each read
// waits for the disk. With 6,800 tables MySQL 8.4 then started in 4 s. After a read of these pages
// with more threads, which took 0.2 s, it started in 1.2 s (issue #25). MariaDB needs no such read:
// it started in 0.3 to 0.7 s with and without it.
enum TableFiles {
    private static let threads = 16
    // With 16 KB, the size of one page, MySQL still started in 2.9 s.
    private static let firstBytes = 65_536

    // A file that Nexus cannot read is no problem here, because the server reads it again. Returns
    // the number of files that it read.
    @discardableResult
    static func readFirstPages(in folder: String, stops: @escaping @Sendable () -> Bool) async -> Int {
        await Task.detached { read(files(in: folder), stops: stops) }.value
    }

    private static func files(in folder: String) -> [String] {
        var files: [String] = []

        FolderWalk.walk(folder, kinds: [.other]) { path, _, _ in
            if path.hasSuffix(".ibd") {
                files.append("\(folder)/\(path)")
            }
        }

        return files
    }

    private static func read(_ files: [String], stops: @Sendable () -> Bool) -> Int {
        let count = Atomic(0)

        DispatchQueue.concurrentPerform(iterations: threads) { thread in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: firstBytes, alignment: 16)
            defer { buffer.deallocate() }

            for index in stride(from: thread, to: files.count, by: threads) {
                guard !stops() else {
                    return
                }

                if readFirstPages(of: files[index], into: buffer) {
                    count.add(1, ordering: .relaxed)
                }
            }
        }

        return count.load(ordering: .relaxed)
    }

    private static func readFirstPages(of file: String, into buffer: UnsafeMutableRawPointer) -> Bool {
        let descriptor = open(file, O_RDONLY | O_CLOEXEC)

        guard descriptor >= 0 else {
            return false
        }

        defer { close(descriptor) }

        return pread(descriptor, buffer, firstBytes, 0) >= 0
    }
}
