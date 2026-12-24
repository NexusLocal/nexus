import Foundation
import NexusCore
import NexusSupervisor

// One connection to MySQL or MariaDB through their own client. The client writes a mark after each
// answer. It stops at the first statement that the server refuses.
final class ClientSession {
    struct Statement {
        let sql: [UInt8]
        var delimiter: [UInt8] = [Byte.semicolon]

        init(_ sql: [UInt8], delimiter: [UInt8] = [Byte.semicolon]) {
            self.sql = sql
            self.delimiter = delimiter
        }

        init(_ sql: String) {
            self.init(Array(sql.utf8))
        }
    }

    private static let mark = "nexus-ok"

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var unread: [UInt8] = []

    // How many SET statements of the file this connection has.
    var appliedSettings = 0

    init(client: String, optionsFile: String, database: String) throws(SQLLoadFailure) {
        process.executableURL = URL(filePath: client)
        process.arguments = [
            "--defaults-file=\(optionsFile)", "-N", "-B", "-n", "-r", "--show-warnings", "--binary-mode", "--comments",
            "--default-character-set=utf8mb4", "--max-allowed-packet=1G", database,
        ]
        process.environment = ChildEnvironment.base()
        process.standardInput = input
        process.standardOutput = output
        // The error of a refused statement is the last line of the output.
        process.standardError = output

        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        do {
            try ProcessLaunch.run(process)
        } catch {
            throw .refused("The client of the database does not start. \(error.localizedDescription)")
        }
    }

    // The lines that the server sent for these statements.
    @discardableResult
    func run(_ statements: [Statement]) throws(SQLLoadFailure) -> [String] {
        // A client that stopped has its reason in the output. So a failed write is no error here.
        for statement in statements {
            guard write(statement) else {
                break
            }
        }

        _ = write(Array("SELECT '\(Self.mark)';\n".utf8))

        var lines: [String] = []

        while let line = readLine() {
            if line == Self.mark {
                return lines
            }

            lines.append(line)
        }

        process.waitUntilExit()

        let errors = lines.filter { $0.hasPrefix("ERROR ") || $0.contains(": ERROR ") }
        let reason = (errors.isEmpty ? lines.suffix(3) : errors[...]).joined(separator: " ")
        throw .refused(reason.isEmpty ? "The connection to the server stopped." : String(reason.prefix(1000)))
    }

    func run(_ sql: String) throws(SQLLoadFailure) -> [String] {
        try run([Statement(sql)])
    }

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    func stop() {
        process.terminate()
    }

    private func write(_ statement: Statement) -> Bool {
        guard statement.delimiter != [Byte.semicolon] else {
            return write(statement.sql) && write(Array("\n;\n".utf8))
        }

        return write(Array("DELIMITER ".utf8) + statement.delimiter + [Byte.newline])
            && write(statement.sql)
            && write([Byte.newline] + statement.delimiter + Array("\nDELIMITER ;\n".utf8))
    }

    private func write(_ bytes: [UInt8]) -> Bool {
        let descriptor = input.fileHandleForWriting.fileDescriptor

        return bytes.withUnsafeBytes { buffer in
            var offset = 0

            while offset < buffer.count {
                let written = Foundation.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)

                if written < 0, errno == EINTR {
                    continue
                }

                guard written > 0 else {
                    return false
                }

                offset += written
            }

            return true
        }
    }

    private func readLine() -> String? {
        while true {
            if let end = unread.firstIndex(of: Byte.newline) {
                let line = String(decoding: unread[..<end], as: UTF8.self)
                unread.removeFirst(end + 1)
                return line
            }

            var part = [UInt8](repeating: 0, count: 1 << 14)
            let count = read(output.fileHandleForReading.fileDescriptor, &part, part.count)

            if count < 0, errno == EINTR {
                continue
            }

            guard count > 0 else {
                guard !unread.isEmpty else {
                    return nil
                }

                let rest = String(decoding: unread, as: UTF8.self)
                unread.removeAll()
                return rest
            }

            unread += part[..<count]
        }
    }
}
