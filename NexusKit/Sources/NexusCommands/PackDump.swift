import Foundation
import NexusCore
import NexusSQL

// nexus pack-dump. nexusd puts it between the dump program of a database and the file. It compresses
// on four cores and checks that the dump is complete. NexusCLI.main runs it before the parser, so it
// is not in nexus --help.
//
//     nexus pack-dump --plan <json>
//
// The plan is a DumpPackPlan.
enum PackDumpRun {
    static let name = "pack-dump"
    static let usageError: Int32 = 64
    static let failure: Int32 = 74

    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2, arguments[0] == "--plan", let plan = try? JSONDecoder().decode(DumpPackPlan.self, from: Data(arguments[1].utf8)) else {
            fail("Usage: nexus pack-dump --plan <json>")
            return usageError
        }

        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 1)
        defer { chunk.deallocate() }

        do {
            let packer = try DumpPacker(plan: plan, write: writeOut)

            while true {
                let count = read(STDIN_FILENO, chunk.baseAddress, chunk.count)

                if count < 0, errno == EINTR {
                    continue
                }

                guard count >= 0 else {
                    throw DumpPackFailure(text: "The dump cannot be read: \(String(cString: strerror(errno))).")
                }

                guard count > 0 else {
                    break
                }

                try packer.feed(UnsafeRawBufferPointer(rebasing: chunk[0..<count]))
            }

            try packer.finish()
            return 0
        } catch let problem as DumpPackFailure {
            fail(problem.text)
            return failure
        } catch {
            fail(ErrorText.plain(error))
            return failure
        }
    }

    private static func writeOut(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0

            while offset < buffer.count {
                let written = Foundation.write(STDOUT_FILENO, buffer.baseAddress! + offset, buffer.count - offset)

                if written < 0, errno == EINTR {
                    continue
                }

                guard written > 0 else {
                    throw DumpPackFailure(text: "The file cannot be written: \(String(cString: strerror(errno))).")
                }

                offset += written
            }
        }
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }
}
