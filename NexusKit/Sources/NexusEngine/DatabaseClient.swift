import Foundation
import NexusConfig
import NexusCore
import NexusRuntime
import NexusSQL
import NexusSupervisor

// Runs SQL on one server with the client of an instance. MySQL and MariaDB get the password in an
// option file and PostgreSQL in the environment. So no password shows in the process list. The
// host of a PostgreSQL endpoint can be the folder of its socket.
struct DatabaseClient {
    let tools: DatabaseTools
    let endpoint: DatabaseEndpoint
    let options: URL

    private var kind: DatabaseKind { tools.kind }

    private var postgreSQLEnvironment: [String: String] {
        var environment = ["PGPASSWORD": endpoint.account.password]
        environment["PGCONNECT_TIMEOUT"] = endpoint.connectTimeout.map(String.init)
        return environment
    }

    func prepare() throws {
        guard kind.usesMySQLProtocol else {
            return
        }

        let plugins = tools.runtime.folder.appending(path: "lib/plugin", directoryHint: .isDirectory)
        let text = DatabaseConfig.clientOptions(host: endpoint.host, port: endpoint.port, account: endpoint.account, pluginFolder: plugins, socket: endpoint.socket, connectTimeout: endpoint.connectTimeout)
        try Data(text.utf8).write(to: options)
    }

    // Names are checked with DatabaseName.validated, so they have no quotes.
    func exists(_ name: String) async throws -> Bool {
        let sql = kind.usesMySQLProtocol
            ? "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(name)'"
            : "SELECT COUNT(*) FROM pg_database WHERE datname = '\(name)'"

        return try await query(sql) == "1"
    }

    func checkExists(_ name: String) async throws {
        guard try await exists(name) else {
            throw PointDatabaseMissing(description: "\(tools.id) has no database \(name).")
        }
    }

    // A foreign key of another database would point to a table that goes away. MariaDB drops the tables
    // of a database one by one until it reaches that table, and the others are then gone.
    func checkForeignKeys(to name: String) async throws {
        guard kind.usesMySQLProtocol else {
            return
        }

        let text = SQLName.string(name)
        let rows = try await rows("SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA = \(text) AND TABLE_SCHEMA <> \(text)")
        let others = rows.filter { $0.count == 2 && !HelperDatabase.isHelper($0[0]) }

        guard let first = others.first else {
            return
        }

        throw RuntimeError.unsupported("The table \(first[1]) of the database \(first[0]) has a foreign key to \(name). Nexus cannot replace \(name) then, because that foreign key would point to a table that goes away. Remove the foreign key first.")
    }

    @discardableResult
    func query(_ sql: String, database: String? = nil) async throws -> String {
        guard kind.usesMySQLProtocol else {
            let command = Command(
                executable: tools.client,
                arguments: ["-X", "-q", "-A", "-t", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-h", endpoint.host, "-p", String(endpoint.port), "-U", endpoint.account.user, "-d", database ?? "postgres", "-c", sql],
                environment: postgreSQLEnvironment
            )
            return try await CommandRunner.run(command).trimmed
        }

        let command = Command(
            executable: tools.client,
            arguments: ["--defaults-file=\(options.path(percentEncoded: false))", "-N", "-B", "-e", sql] + (database.map { [$0] } ?? [])
        )
        return try await CommandRunner.run(command).trimmed
    }

    // A client for statements on its standard input. It stops at the first statement that fails, and
    // it gives each answer at once.
    var sessionCommand: Command {
        guard kind.usesMySQLProtocol else {
            return Command(
                executable: tools.client,
                arguments: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-h", endpoint.host, "-p", String(endpoint.port), "-U", endpoint.account.user, "-d", "postgres"],
                environment: postgreSQLEnvironment
            )
        }

        return Command(executable: tools.client, arguments: ["--defaults-file=\(options.path(percentEncoded: false))", "-N", "-B", "-n"])
    }

    // The client of MySQL or MariaDB that loads a dump from its standard input. filter is for sed, and
    // first is a command that changes the dump before it. pipefail gives the exit status of the client, so
    // a refused table stops the load. LC_ALL=C lets sed read bytes that are no valid text.
    func loadCommand(into database: String, filter: String?, first: MySQLLoad.Filter? = nil, session: String? = nil) -> Command {
        let arguments = ["--defaults-file=\(options.path(percentEncoded: false))", "--default-character-set=utf8mb4", "--max-allowed-packet=1G", DatabaseConfig.plainDump]
            + (session.map { ["--init-command=\($0)"] } ?? []) + [database]

        guard let filter else {
            return Command(executable: tools.client, arguments: arguments)
        }

        let start = first.map { "\($0.script) | " } ?? ""

        return Command(
            executable: URL(filePath: "/bin/bash"),
            arguments: ["-c", "set -o pipefail; \(start)" + #"LC_ALL=C /usr/bin/sed -E "$1" | "$2" "${@:3}""#, "load", filter, tools.client.path(percentEncoded: false)] + arguments,
            environment: first?.environment ?? [:],
            name: tools.client.lastPathComponent
        )
    }

    // Runs SQL that holds a password. The SQL goes in a private file next to the option file and
    // reaches the client on its standard input. So the password does not show in the process
    // list as an argument does.
    func script(_ sql: String) async throws {
        let file = options.deletingLastPathComponent().appending(path: "script-\(UUID().uuidString).sql")
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: Data(sql.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write \(file.path(percentEncoded: false)).")
        }
        defer { try? FileManager.default.removeItem(at: file) }

        let client = kind.usesMySQLProtocol
            ? Command(executable: tools.client, arguments: ["--defaults-file=\(options.path(percentEncoded: false))", "-N", "-B"])
            : Command(
                executable: tools.client,
                arguments: ["-X", "-q", "-v", "ON_ERROR_STOP=1", "-h", endpoint.host, "-p", String(endpoint.port), "-U", endpoint.account.user, "-d", "postgres"],
                environment: postgreSQLEnvironment
            )

        try await CommandRunner.pipe(Command(executable: URL(filePath: "/bin/cat"), arguments: [file.path(percentEncoded: false)]), into: client)
    }

    // The answer of a long script of PostgreSQL. An argument has a size limit and a file has none.
    func output(ofScript sql: String, database: String) async throws -> String {
        let file = options.deletingLastPathComponent().appending(path: "script-\(UUID().uuidString).sql")
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: Data(sql.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write \(file.path(percentEncoded: false)).")
        }
        defer { try? FileManager.default.removeItem(at: file) }

        return try await CommandRunner.run(Command(
            executable: tools.client,
            arguments: ["-X", "-q", "-A", "-t", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-h", endpoint.host, "-p", String(endpoint.port), "-U", endpoint.account.user, "-d", database, "-f", file.path(percentEncoded: false)],
            environment: postgreSQLEnvironment
        )).trimmed
    }

    // Each row of the answer, with its columns.
    func rows(_ sql: String, database: String? = nil) async throws -> [[String]] {
        Self.rows(in: try await query(sql, database: database))
    }

    // MySQL 8.0 and later give table sizes of up to a day ago, unless the session asks for the
    // current sizes. MariaDB and MySQL before 8.0 do not know that setting. Only for that error
    // the query runs again without the setting. So a server that does not answer costs one wait.
    func queryWithCurrentSizes(_ sql: String) async throws -> String {
        let setting = "information_schema_stats_expiry"

        do {
            return try await query("SET SESSION \(setting) = 0;\n\(sql)")
        } catch CommandError.failed(_, _, let output) where output.contains(setting) {
            return try await query(sql)
        }
    }

    static func rows(in answer: String) -> [[String]] {
        answer
            .split(separator: "\n")
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    }
}
