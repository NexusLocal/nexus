import Foundation
import NexusConfig
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSQL
import NexusSupervisor

// The restore points of PostgreSQL. 18 and 19 clone a database inside the server, which takes less than
// a second for each size and no disk space. 14 to 17 copy each byte for that. So they get a dump of
// pg_dump -Fc. The way back loads or copies next to the old database, and then swaps the two with
// two renames in one transaction. The old database stays as the restore point of the state of now.
struct PostgreSQLPointEngine: PointEngine {
    static let dumpFile = "database.dump"
    static let lastLine = "PostgreSQL database dump complete"
    static let noteFile = "postgresql-swap.json"
    // {database} between double quotes, as format('%I') writes it.
    private static let place = "{database}"
    private static let connections = 8

    let tools: DatabaseTools
    let client: DatabaseClient
    let database: String
    let command: URL

    // What the swap needs after a stop of nexusd. The renames are both done or both not done.
    struct Note: Codable, Sendable, Equatable {
        // The state before the way back, in the old database.
        let undo: PointContent
    }

    var keepsOldState: Bool { true }

    private var clonesInServer: Bool {
        !VersionLine.isOlder(tools.runtime.line, than: "18")
    }

    private func quoted(_ name: String) -> String {
        DatabaseConfig.identifier(name, kind: .postgresql)
    }

    private func literal(_ value: String) -> String {
        PostgreSQLAccess.string(value)
    }

    // PostgreSQL counts the changed rows of each database, and keeps the counts after a normal stop.
    private func changeCount() async throws -> String {
        try await client.query("SELECT concat_ws(' ', tup_inserted, tup_updated, tup_deleted) FROM pg_stat_database WHERE datname = \(literal(database))")
    }

    func hasChanged(since date: Date, content: PointContent) async throws -> Bool {
        try await content.changeCount != changeCount()
    }

    func createEmpty() async throws {
        try await client.query("CREATE DATABASE \(quoted(database))")
    }

    func measure() async throws -> DatabaseMeasure {
        try await client.checkExists(database)

        let answer = try await client.query("SELECT COALESCE(SUM(pg_table_size(c.oid)), 0), pg_database_size(current_database()), COUNT(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'", database: database)
        let values = answer.split(separator: "\t").compactMap { Int64($0) }

        guard values.count == 3 else {
            throw RuntimeError.unsupported("Nexus cannot read the size of \(database): \(answer)")
        }

        return DatabaseMeasure(bytes: values[0], diskBytes: values[1], tables: Int(values[2]))
    }

    // MARK: Save

    func save(into folder: URL, id: String, progress: TaskProgress) async throws -> PointContent {
        var content = PointContent(settings: try await settings(), serverVersion: try await client.query("SHOW server_version"))
        content.create = try await createStatement()
        content.changeCount = try await changeCount()

        // A crash of the server empties an unlogged table, also in a copy of the database.
        let hasUnloggedTables = try await client.query("SELECT EXISTS(SELECT 1 FROM pg_class WHERE relpersistence = 'u' AND relkind = 'r')", database: database) == "t"

        if clonesInServer, !hasUnloggedTables {
            let point = HelperDatabase.name(.point, id: id)
            try await copy(database, to: point)
            content.database = point
            return content
        }

        content.file = Self.dumpFile
        try await dump(to: folder.appending(path: Self.dumpFile), arguments: ["-Fc", "-Z", "1"], progress: progress)
        return content
    }

    // pg_dump writes the places of the tables at the end, so pg_restore can load them at the same time.
    // It needs a file for that and no pipe. So the size of the file gives the progress.
    private func dump(to file: URL, arguments: [String], progress: TaskProgress) async throws {
        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        let expected = progress.current.total.map { Double($0) * 0.4 }
        let watch = Task {
            while (try? await Task.sleep(for: .milliseconds(300))) != nil {
                guard let expected, expected > 0, let size = NexusEngine.fileSize(partial) else {
                    continue
                }

                progress.update { $0.completed = Int64(min(0.99, Double(size) / expected) * Double($0.total ?? 0)) }
            }
        }
        defer { watch.cancel() }

        try await CommandRunner.run(program("pg_dump", ["-d", database] + arguments + ["-f", partial.path(percentEncoded: false)]))
        try DumpFile.place(partial, at: file)
    }

    private func program(_ name: String, _ arguments: [String]) -> Command {
        Command(
            executable: tools.bin(name),
            arguments: ["-h", client.endpoint.host, "-p", String(client.endpoint.port), "-U", client.endpoint.account.user] + arguments,
            environment: ["PGPASSWORD": client.endpoint.account.password]
        )
    }

    // What belongs to the database itself: the owner, the rights, the comment, the connection limit and
    // the settings of ALTER DATABASE and ALTER ROLE ... IN DATABASE. Neither a copy inside the server
    // nor a dump has them. A setting with a list keeps its own quotes, because one text in quotes
    // would be one wrong name.
    private func settings() async throws -> [String] {
        let lists = "'search_path', 'temp_tablespaces', 'session_preload_libraries', 'local_preload_libraries', 'shared_preload_libraries', 'unix_socket_directories'"
        let (source, target) = (literal(database), literal(Self.place))
        let sql = """
            SELECT format('ALTER DATABASE %I OWNER TO %s', \(target), datdba::regrole) FROM pg_database WHERE datname = \(source);
            SELECT format('ALTER DATABASE %I CONNECTION LIMIT %s', \(target), datconnlimit) FROM pg_database WHERE datname = \(source);
            SELECT format('COMMENT ON DATABASE %I IS %L', \(target), shobj_description(oid, 'pg_database')) FROM pg_database WHERE datname = \(source);
            SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', \(target)) FROM pg_database WHERE datname = \(source) AND datacl IS NOT NULL;
            SELECT format('REVOKE ALL ON DATABASE %I FROM %s', \(target), datdba::regrole) FROM pg_database WHERE datname = \(source) AND datacl IS NOT NULL;
            SELECT format('GRANT %s ON DATABASE %I TO %s%s', privilege_type, \(target), CASE WHEN grantee = 0 THEN 'PUBLIC' ELSE grantee::regrole::text END, CASE WHEN is_grantable THEN ' WITH GRANT OPTION' ELSE '' END) FROM pg_database, aclexplode(datacl) WHERE datname = \(source);
            SELECT format('ALTER %s SET %I = %s', CASE WHEN setrole = 0 THEN format('DATABASE %I', \(target)) ELSE format('ROLE %s IN DATABASE %I', setrole::regrole, \(target)) END, name, CASE WHEN name IN (\(lists)) THEN value ELSE quote_literal(value) END) \
            FROM pg_db_role_setting, unnest(setconfig) c, LATERAL (SELECT split_part(c, '=', 1) AS name, substr(c, strpos(c, '=') + 1) AS value) x WHERE setdatabase = (SELECT oid FROM pg_database WHERE datname = \(source));
            """

        // A comment can have more than one line. So each statement ends with a mark.
        let marked = sql.replacing("SELECT format(", with: "SELECT chr(1) || format(")
        return try await client.output(ofScript: marked, database: "postgres")
            .split(separator: "\u{1}")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
    }

    // A new database gets the encoding and the sort order of the server. ORDER BY would then give
    // another order.
    private func createStatement() async throws -> String {
        var parts = "format('ENCODING %L LC_COLLATE %L LC_CTYPE %L', pg_encoding_to_char(encoding), datcollate, datctype)"

        if !VersionLine.isOlder(tools.runtime.line, than: "15") {
            let column = VersionLine.isOlder(tools.runtime.line, than: "17") ? "daticulocale" : "datlocale"
            parts += " || CASE datlocprovider WHEN 'i' THEN ' LOCALE_PROVIDER icu' WHEN 'b' THEN ' LOCALE_PROVIDER builtin' ELSE ' LOCALE_PROVIDER libc' END"
            parts += " || CASE datlocprovider WHEN 'i' THEN format(' ICU_LOCALE %L', \(column)) WHEN 'b' THEN format(' BUILTIN_LOCALE %L', \(column)) ELSE '' END"
        }

        if !VersionLine.isOlder(tools.runtime.line, than: "16") {
            parts += " || CASE WHEN daticurules IS NOT NULL THEN format(' ICU_RULES %L', daticurules) ELSE '' END"
        }

        return try await client.query("SELECT format('CREATE DATABASE %I TEMPLATE template0 ', \(literal(Self.place))) || \(parts) FROM pg_database WHERE datname = \(literal(database))")
    }

    private func statement(_ text: String, for name: String) -> String {
        text.replacing(quoted(Self.place), with: quoted(name))
    }

    // MARK: Connections

    // The copy and the rename need a database without connections. The statement starts first and
    // waits, and then the open connections close. New connections wait too, so a normal request of the
    // site gets no error. A program with an open connection, such as a queue worker, must connect again.
    private func run(_ sql: String, closingConnectionsTo names: [String]) async throws {
        let list = names.map(literal).joined(separator: ", ")
        let close = "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname IN (\(list)) AND pid <> pg_backend_pid()"
        let closing = Task {
            try await Task.sleep(for: .milliseconds(20))

            while !Task.isCancelled {
                _ = try? await client.query(close)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { closing.cancel() }

        // The statement goes on after a stop of the task, because a half swap does not exist.
        _ = try await Task { try await client.query(sql) }.value
    }

    private func copy(_ source: String, to target: String) async throws {
        let line = tools.runtime.line
        let strategy = VersionLine.isOlder(line, than: "15") ? "" : " STRATEGY FILE_COPY"
        let method = clonesInServer ? "SET file_copy_method = clone; " : ""

        do {
            // CREATE DATABASE runs outside a transaction. psql -c sends more statements as one. So the
            // script comes from a file.
            let sql = "\(method)\nCREATE DATABASE \(quoted(target)) TEMPLATE \(quoted(source))\(strategy);"
            try await runScript(sql, closingConnectionsTo: [source])
        } catch {
            await Task { await dropDatabase(target) }.value
            throw error
        }
    }

    private func runScript(_ sql: String, closingConnectionsTo names: [String]) async throws {
        let list = names.map(literal).joined(separator: ", ")
        let close = "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname IN (\(list)) AND pid <> pg_backend_pid()"
        let closing = Task {
            try await Task.sleep(for: .milliseconds(20))

            while !Task.isCancelled {
                _ = try? await client.query(close)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { closing.cancel() }

        _ = try await client.output(ofScript: sql, database: "postgres")
    }

    private func dropDatabase(_ name: String) async {
        _ = try? await client.query("DROP DATABASE IF EXISTS \(quoted(name)) WITH (FORCE)")
    }

    // MARK: Go back

    func goBack(to content: PointContent, in folder: URL, id: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        let new = HelperDatabase.name(.new, id: id)
        let old = HelperDatabase.name(.point, id: id)
        let undo = PointContent(database: old, create: try await createStatement(), settings: try await settings(), serverVersion: content.serverVersion)

        if let point = content.database {
            guard try await client.exists(point) else {
                throw RestorePointDamaged()
            }

            try await copy(point, to: new)
        } else {
            try await load(content, in: folder, into: new, progress: progress)
        }

        for setting in content.settings {
            try await client.query(statement(setting, for: new))
        }

        try JSONEncoder().encode(Note(undo: undo)).write(to: journal.appending(path: Self.noteFile), options: .atomic)
        try Task.checkCancellation()
        try await run("ALTER DATABASE \(quoted(database)) RENAME TO \(quoted(old)); ALTER DATABASE \(quoted(new)) RENAME TO \(quoted(database))", closingConnectionsTo: [database, new])

        return PointReturn(undo: undo)
    }

    // The old database has its new name only after both renames. The server can still do them after its
    // client stopped. The first DROP then waits for the renames, and finds nothing after them. So the
    // look at the old database comes second, and that one never goes away with a note.
    func recover(from journal: URL, id: String) async throws -> PointReturn? {
        let old = HelperDatabase.name(.point, id: id)
        let note = try PointJournal.note(Note.self, at: journal.appending(path: Self.noteFile))

        try await client.query("DROP DATABASE IF EXISTS \(quoted(HelperDatabase.name(.new, id: id))) WITH (FORCE)")

        if let note {
            return try await client.exists(old) ? PointReturn(undo: note.undo) : nil
        }

        // A save that did not end.
        try await client.query("DROP DATABASE IF EXISTS \(quoted(old)) WITH (FORCE)")
        return nil
    }

    private func load(_ content: PointContent, in folder: URL, into new: String, progress: TaskProgress) async throws {
        guard let file = content.file.map({ folder.appending(path: $0) }), FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            throw RestorePointDamaged()
        }

        let path = file.path(percentEncoded: false)

        // pg_restore -l says that a damaged file is good. This reads all of it.
        do {
            try await CommandRunner.run(Command(executable: tools.bin("pg_restore"), arguments: ["-f", "/dev/null", path]))
        } catch is CommandError {
            throw RestorePointDamaged()
        }

        try await client.query(statement(content.create ?? "CREATE DATABASE \(quoted(Self.place)) TEMPLATE template0", for: new))

        let watch = Task {
            while (try? await Task.sleep(for: .milliseconds(500))) != nil {
                let size = Int64((try? await client.query("SELECT pg_database_size(\(literal(new)))")) ?? "") ?? 0
                progress.update { $0.completed = min(size, Int64(Double($0.total ?? 0) * 0.99)) }
            }
        }
        defer { watch.cancel() }

        // Without -e, pg_restore goes on after an error, and a table can miss all its rows.
        do {
            try await CommandRunner.run(program("pg_restore", ["-d", new, "-e", "-j", String(Self.connections), path]))
        } catch CommandError.failed(_, _, let output) {
            throw RuntimeError.unsupported("PostgreSQL does not load this restore point: \(ErrorDetails.summary(of: output))")
        }

        // Without new statistics the first queries of the site would be slow.
        try await client.query("ANALYZE", database: new)
    }

    // MARK: Export

    private static let exportOptions = ["--no-owner", "--no-privileges"]

    func export(to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        guard format != .postgresqlArchive else {
            try await dump(to: file, arguments: ["-Fc", "-Z", "1"] + Self.exportOptions, progress: progress)
            return PointExport()
        }

        let dump = program("pg_dump", ["-d", database, "--clean", "--if-exists"] + Self.exportOptions)
        try await write(dump, to: file, format: format, progress: progress)
        return PointExport()
    }

    func export(_ content: PointContent, in folder: URL, to file: URL, format: ExportFormat, progress: TaskProgress) async throws -> PointExport {
        if let point = content.database {
            return try await PostgreSQLPointEngine(tools: tools, client: client, database: point, command: command).export(to: file, format: format, progress: progress)
        }

        guard let source = content.file.map({ folder.appending(path: $0).path(percentEncoded: false) }) else {
            throw RestorePointDamaged()
        }

        guard format != .postgresqlArchive else {
            try DumpFile.copy(URL(filePath: source), to: file)
            // This file still has the owner and the rights of each table, and another server may not
            // know those users.
            return PointExport(loadCommand: "pg_restore --no-owner --no-privileges -d '\(database)' '\(file.lastPathComponent)'")
        }

        let restore = Command(executable: tools.bin("pg_restore"), arguments: ["-f", "-", "--clean", "--if-exists"] + Self.exportOptions + [source])
        try await write(restore, to: file, format: format, progress: progress)
        return PointExport()
    }

    private func write(_ dump: Command, to file: URL, format: ExportFormat, progress: TaskProgress) async throws {
        try await DumpFile.write(dump, plan: DumpPackPlan(compresses: format == .sqlGzip, lastLine: Self.lastLine), command: command, to: file, observer: { progress.count($0.count) }) { [database] in
            "\(dump.name) wrote nothing for \(DumpFile.quietLimitText), so Nexus stopped it. A program can hold a lock on \(database)."
        }
    }

    func remove(_ content: PointContent) async throws {
        if let point = content.database {
            try await client.query("DROP DATABASE IF EXISTS \(quoted(point)) WITH (FORCE)")
        }
    }
}
