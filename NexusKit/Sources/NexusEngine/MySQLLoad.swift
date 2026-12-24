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

    private func loader(into database: String, report: URL) throws -> Command {
        var plan = SQLLoadPlan(client: tools.client.path(percentEncoded: false), optionsFile: client.options.path(percentEncoded: false), database: database)
        plan.convertsFromMariaDB = convertsFromMariaDB
        plan.keepsObjectsForLater = keepsObjectsForLater
        plan.sessionSQL = ownSessionSQL + sessionSQL
        plan.rowSessionSQL = rowSessionSQL
        plan.report = report.path(percentEncoded: false)

        return Command(
            executable: command,
            arguments: ["load-dump", "--plan", String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)],
            name: tools.client.lastPathComponent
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

    static func allowLargePackets(_ client: DatabaseClient) async throws -> Int64 {
        let old = Int64(try await client.query("SELECT @@global.max_allowed_packet")) ?? largestPacket

        if old < largestPacket {
            try await client.query("SET GLOBAL max_allowed_packet = \(largestPacket)")
        }

        return old
    }

    static func restorePacketLimit(_ old: Int64, _ client: DatabaseClient) async {
        guard old < largestPacket else {
            return
        }

        _ = try? await client.query("SET GLOBAL max_allowed_packet = \(old)")
    }
}
