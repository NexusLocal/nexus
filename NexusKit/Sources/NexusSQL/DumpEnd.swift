import Foundation
import Synchronization

// The client of a server loads a dump that is cut off after a complete row without an error. The
// tools of the servers write a last line, so a dump of such a tool without that line is not complete.
public final class DumpEnd: Sendable {
    public static let startSize = 4000
    public static let mysqlLine = "Dump completed"
    // Duplicator, the backup plugin of WordPress, writes its own dump.
    static let duplicatorStart = "/* DUPLICATOR"
    static let duplicatorLine = "DUPLICATOR_MYSQLDUMP_EOF"
    private static let endSize = 64 << 10

    private static let tools = [
        (start: "-- PostgreSQL database dump\n", line: "PostgreSQL database dump complete"),
        (start: "-- PostgreSQL database cluster dump\n", line: "PostgreSQL database cluster dump complete"),
        (start: "-- MySQL dump ", line: mysqlLine),
        (start: "-- MariaDB dump ", line: mysqlLine),
        (start: duplicatorStart, line: duplicatorLine),
    ]

    private struct Part {
        var start = Data()
        var end = Data()
        // The end of a file without a last line does not matter.
        var hasNoLine = false
    }

    private let part = Mutex(Part())

    public init() {}

    // The last line of a dump with these first bytes, or nil when no tool of a server made it.
    public static func line(ofDumpWithStart start: some Collection<UInt8>) -> String? {
        let text = "\n" + String(decoding: start, as: UTF8.self).replacing("\r\n", with: "\n")
        return tools.first { text.contains("\n\($0.start)") }?.line
    }

    public static func missingText(_ line: String) -> String {
        "The last line of the dump, \"\(line)\", is not there. So the file is not complete."
    }

    public func read(_ data: Data) {
        part.withLock { part in
            guard !part.hasNoLine else {
                return
            }

            if part.start.count < Self.startSize {
                part.start += data.prefix(Self.startSize - part.start.count)
                part.hasNoLine = part.start.count == Self.startSize && Self.line(ofDumpWithStart: part.start) == nil
            }

            if data.count >= Self.endSize {
                part.end = Data(data.suffix(Self.endSize))
                return
            }

            part.end += data

            if part.end.count > 2 * Self.endSize {
                part.end = Data(part.end.suffix(Self.endSize))
            }
        }
    }

    // The last line, when it is not there.
    public var missingLine: String? {
        part.withLock { part in
            guard let line = Self.line(ofDumpWithStart: part.start), !String(decoding: part.end, as: UTF8.self).contains(line) else {
                return nil
            }

            return line
        }
    }
}
