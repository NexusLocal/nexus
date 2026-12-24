import Foundation
import NexusConfig
import NexusCore
import NexusRuntime
import NexusSQL
import NexusSupervisor
import Synchronization

// Loads a dump into an empty database of MySQL or MariaDB with nexus load-dump. That program sends the
// rows over 8 connections. A file that it does not understand goes through the client of the
// server in one go.
struct MySQLLoad: Sendable {
    // The program nexus of this build.
    let command: URL
    let tools: DatabaseTools
    let client: DatabaseClient
    // A private folder. The caller removes it.
    let work: URL
    var convertsFromMariaDB = false
    var keepsObjectsForLater = false
    // The settings of an import, for a dump that brings none of its own.
    var sessionSQL: [String] = []
    // Changes the dump before the loader reads it.
    var filter: Filter?

    // A command for bash that reads the dump on its standard input.
    struct Filter: Sendable {
        let script: String
        let environment: [String: String]
    }

    enum Outcome: Sendable {
        case loaded(SQLLoadReport)
        // The normal client must load the file into a new database.
        case notUnderstood(reason: String)
    }

    // The clients of the server give the reason of a refused statement. The other failures have a
    // text for the user already.
    func run(_ reader: Command, into database: String, observer: (@Sendable (Data) -> Void)? = nil) async throws -> Outcome {
        let report = work.appending(path: "load-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: report) }

        let loader = try loader(into: database, report: report)

        do {
            try await CommandRunner.pipe(reader, into: loader, observer: observer)
        } catch CommandError.failed(let program, let status, let output) where program == loader.name {
            switch status {
            case SQLLoadFailure.notUnderstood("").status:
                return .notUnderstood(reason: output)
            case SQLLoadFailure.incomplete("").status, SQLLoadFailure.needsUser("").status:
                throw RuntimeError.unsupported(output)
            default:
                throw CommandError.failed(program: program, status: status, output: output)
            }
        }

        return .loaded(try JSONDecoder().decode(SQLLoadReport.self, from: Data(contentsOf: report)))
    }

    // Loads into an empty database. fallback is the client of the server, for a file that the loader
    // does not understand. The loader can stop in the middle of the file, so the client starts in a
    // database that Nexus made again. Each of the two gets an observer of its own, so a count starts
    // again.
    func run(_ reader: Command, into database: String, fallback: Command, observer: () -> (@Sendable (Data) -> Void)?) async throws -> [SQLLoadReport.ChangedRows] {
        try await Self.withLargePackets(client) {
            let settings = DatabaseClient.rows(in: try await client.query(EmptyDatabase.settingsQuery(database, kind: tools.kind))).first ?? []

            if case .loaded(let report) = try await run(reader, into: database, observer: observer()) {
                return report.changedRows
            }

            // After a stop, the server can still make the database that its client asked for. So a stop
            // waits for the end of these statements.
            try await Task {
                for statement in EmptyDatabase.statements(database, kind: tools.kind, settings: settings) {
                    try await client.query(statement)
                }
            }.value
            try Task.checkCancellation()

            try await DumpEnd.pipe(reader, into: fallback, observer: observer())
            return []
        }
    }

    private func loader(into database: String, report: URL) throws -> Command {
        var plan = SQLLoadPlan(client: tools.client.path(percentEncoded: false), optionsFile: client.options.path(percentEncoded: false), database: database)
        plan.convertsFromMariaDB = convertsFromMariaDB
        plan.keepsObjectsForLater = keepsObjectsForLater
        plan.sessionSQL = ownSessionSQL + sessionSQL
        plan.rowSessionSQL = rowSessionSQL
        plan.report = report.path(percentEncoded: false)

        let name = tools.client.lastPathComponent
        let arguments = ["load-dump", "--plan", String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)]

        guard let filter else {
            return Command(executable: command, arguments: arguments, name: name)
        }

        return Command(
            executable: URL(filePath: "/bin/bash"),
            arguments: ["-c", "set -o pipefail; \(filter.script) | \"$@\"", "load", command.path(percentEncoded: false)] + arguments,
            environment: filter.environment,
            name: name
        )
    }

    // A foreign key can name an index that is not unique, in a database that came from MySQL 8.0. New
    // versions save such a table and refuse to make it again.
    private var ownSessionSQL: [String] {
        tools.kind == .mysql && !VersionLine.isOlder(tools.runtime.line, than: "8.4") ? ["SET SESSION restrict_fk_on_non_standard_key=OFF"] : []
    }

    // With READ COMMITTED the connections for the rows of one table block each other less often. The
    // other settings make the indexes of a large table about 10% faster.
    private var rowSessionSQL: [String] {
        let isolation = "SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED"

        guard tools.kind == .mysql else {
            return [isolation]
        }

        return [isolation, "SET SESSION innodb_ddl_buffer_size=268435456", "SET SESSION innodb_ddl_threads=8", "SET SESSION innodb_parallel_read_threads=8"]
    }

    // The server refuses a statement above its max_allowed_packet, 16 MB in MariaDB and 64 MB in MySQL. A
    // dump writes a binary value with twice its size. So the limit goes up during a load. A new
    // connection gets the limit, and a restart of the server ends it.
    static let largestPacket: Int64 = 1 << 30

    static func withLargePackets<Answer>(_ client: DatabaseClient, _ work: () async throws -> Answer) async throws -> Answer {
        try await PacketLimits.shared.raise(for: client)

        do {
            let answer = try await work()
            await PacketLimits.shared.putBack(for: client)
            return answer
        } catch {
            // A stopped task stops each program that it starts. So this has a task of its own.
            await Task { await PacketLimits.shared.putBack(for: client) }.value
            throw error
        }
    }

    fileprivate static func allowLargePackets(_ client: DatabaseClient) async throws -> Int64 {
        let old = Int64(try await client.query("SELECT @@global.max_allowed_packet")) ?? largestPacket

        if old < largestPacket {
            try await client.query("SET GLOBAL max_allowed_packet = \(largestPacket)")
        }

        return old
    }

    fileprivate static func restorePacketLimit(_ old: Int64, _ client: DatabaseClient) async {
        guard old < largestPacket else {
            return
        }

        _ = try? await client.query("SET GLOBAL max_allowed_packet = \(old)")
    }
}

// Two loads into one server can run at the same time. The first one raises the limit, and the last one
// puts back the old limit.
private actor PacketLimits {
    static let shared = PacketLimits()

    private struct Limit {
        var loads = 0
        let old: Task<Int64, any Error>
    }

    private var limits: [String: Limit] = [:]
    private var lastRestores: [String: Task<Void, Never>] = [:]

    func raise(for client: DatabaseClient) async throws {
        let server = client.endpoint.address
        let lastRestore = lastRestores[server]

        var limit = limits[server] ?? Limit(old: Task {
            await lastRestore?.value
            return try await MySQLLoad.allowLargePackets(client)
        })
        limit.loads += 1
        limits[server] = limit

        do {
            _ = try await limit.old.value
        } catch {
            await putBack(for: client)
            throw error
        }
    }

    func putBack(for client: DatabaseClient) async {
        let server = client.endpoint.address

        guard var limit = limits[server] else {
            return
        }

        limit.loads -= 1
        limits[server] = limit.loads > 0 ? limit : nil

        guard limit.loads == 0 else {
            return
        }

        let old = limit.old
        let restore = Task {
            guard let value = try? await old.value else {
                return
            }

            await MySQLLoad.restorePacketLimit(value, client)
        }
        lastRestores[server] = restore
        await restore.value
    }
}

// The client of a server loads a dump that is cut off after a complete row without an error. The
// tools of the servers write a last line, so a dump of such a tool without that line is not complete.
final class DumpEnd: Sendable {
    private struct Part {
        var start = Data()
        var end = Data()
    }

    private static let startSize = 4000
    private static let endSize = 64 << 10
    private static let tools = [
        (start: "-- PostgreSQL database dump\n", end: "PostgreSQL database dump complete"),
        (start: "-- PostgreSQL database cluster dump\n", end: "PostgreSQL database cluster dump complete"),
        (start: "-- MySQL dump ", end: "Dump completed"),
        (start: "-- MariaDB dump ", end: "Dump completed"),
    ]

    private let part = Mutex(Part())

    func read(_ data: Data) {
        part.withLock { part in
            if part.start.count < Self.startSize {
                part.start += data.prefix(Self.startSize - part.start.count)
            }

            part.end = Data((part.end + data.suffix(Self.endSize)).suffix(Self.endSize))
        }
    }

    // The last line that is not there.
    var missingLine: String? {
        let (start, end) = part.withLock { ("\n" + String(decoding: $0.start, as: UTF8.self).replacing("\r\n", with: "\n"), String(decoding: $0.end, as: UTF8.self)) }

        guard let tool = Self.tools.first(where: { start.contains("\n\($0.start)") }), !end.contains(tool.end) else {
            return nil
        }

        return tool.end
    }

    static func pipe(_ reader: Command, into client: Command, secondDecides: Bool = false, observer: (@Sendable (Data) -> Void)?) async throws {
        let end = DumpEnd()

        try await CommandRunner.pipe(reader, into: client, secondDecides: secondDecides) { data in
            end.read(data)
            observer?(data)
        }

        if let line = end.missingLine {
            throw RuntimeError.unsupported("The last line of the dump, \"\(line)\", is not there. So the file is not complete.")
        }
    }
}
