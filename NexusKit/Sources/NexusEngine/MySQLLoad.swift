import Foundation
import NexusConfig
import NexusCore
import NexusRuntime
import NexusSQL
import NexusSupervisor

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

    // Loads into an empty database, and returns what the user must know about the values. fallback is
    // the client of the server, for a file that the loader does not understand. The loader can stop
    // in the middle of the file, so the client starts in a database that Nexus made again. Each of the
    // two gets an observer of its own, so a count starts again.
    func run(_ reader: Command, into database: String, fallback: Command, observer: () -> (@Sendable (Data) -> Void)?) async throws -> String? {
        try await Self.withLargePackets(client) {
            let settings = try await EmptyDatabase.settings(of: database, on: client)

            if case .loaded(let report) = try await run(reader, into: database, observer: observer()) {
                return SQLLoadReport.notice(of: report.changedRows, server: tools.kind.displayName)
            }

            // After a stop, the server can still make the database that its client asked for. So a stop
            // waits for the end of these statements.
            try await Task { try await EmptyDatabase.make(database, settings: settings, on: client) }.value
            try Task.checkCancellation()

            try await DumpEnd.pipe(reader, into: fallback, observer: observer())
            return nil
        }
    }

    private func loader(into database: String, report: URL) throws -> Command {
        var plan = SQLLoadPlan(client: tools.client.path(percentEncoded: false), optionsFile: client.options.path(percentEncoded: false), database: database)
        plan.convertsFromMariaDB = convertsFromMariaDB
        plan.keepsObjectsForLater = keepsObjectsForLater
        plan.sessionSQL = Self.foreignKeySQL(for: tools) + sessionSQL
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
    static func foreignKeySQL(for tools: DatabaseTools) -> [String] {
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

    static func withLargePackets<Answer>(_ client: DatabaseClient, _ work: () async throws -> Answer) async throws -> Answer {
        try await PacketLimits.shared.raise(for: client)

        do {
            let answer = try await work()
            await PacketLimits.shared.putBack(for: client)
            return answer
        } catch {
            await PacketLimits.shared.putBack(for: client)
            throw error
        }
    }
}

// The server refuses a statement above its max_allowed_packet, 16 MB in MariaDB and 64 MB in MySQL. A
// dump writes a binary value with twice its size. So the limit goes up during a load. A new
// connection gets the limit, and a restart of the server ends it. Two loads into one server can run at
// the same time. The first one raises the limit, and the last one puts back the old one.
private actor PacketLimits {
    static let shared = PacketLimits()
    private static let largest: Int64 = 1 << 30

    private struct Server {
        var turns = SerialQueue()
        var loads = 0
        var old = PacketLimits.largest
    }

    private var servers: [String: Server] = [:]

    // The queue runs each turn in a task of its own. So a stop of the caller does not reach it.
    func raise(for client: DatabaseClient) async throws {
        try await servers[client.endpoint.address, default: Server()].turns.run { try await self.addLoad(on: client) }.value
    }

    func putBack(for client: DatabaseClient) async {
        await servers[client.endpoint.address, default: Server()].turns.runWithoutFailure { await self.removeLoad(on: client) }.value
    }

    private func addLoad(on client: DatabaseClient) async throws {
        let server = client.endpoint.address

        if servers[server]?.loads == 0 {
            let old = Int64(try await client.query("SELECT @@global.max_allowed_packet")) ?? Self.largest

            if old < Self.largest {
                try await client.query("SET GLOBAL max_allowed_packet = \(Self.largest)")
            }

            servers[server]?.old = old
        }

        servers[server]?.loads += 1
    }

    private func removeLoad(on client: DatabaseClient) async {
        let server = client.endpoint.address
        servers[server]?.loads -= 1

        guard let limit = servers[server], limit.loads == 0, limit.old < Self.largest else {
            return
        }

        _ = try? await client.query("SET GLOBAL max_allowed_packet = \(limit.old)")
    }
}

extension DumpEnd {
    static func pipe(_ reader: Command, into client: Command, observer: (@Sendable (Data) -> Void)?) async throws {
        let end = DumpEnd()

        try await CommandRunner.pipe(reader, into: client) { data in
            end.read(data)
            observer?(data)
        }

        if let line = end.missingLine {
            throw RuntimeError.unsupported(missingText(line))
        }
    }
}
