import Foundation
import NexusConfig
import NexusCore
import NexusMongoDB
import NexusRuntime
import NexusSQL
import NexusSupervisor

// The content of a restore point on the disk, next to its record.
struct PointContent: Codable, Sendable, Equatable {
    // The dump in the folder of the point. nil for a database that stays on its server.
    var file: String?
    // The exact values of the FLOAT columns of MySQL and MariaDB. Their dump has only 6 digits.
    var exactFloats: String?
    // The database on the server that holds the state, for PostgreSQL.
    var database: String?
    // CREATE DATABASE with the encoding and the sort order of the database, for PostgreSQL.
    var create: String?
    // How many rows changed until the save, for PostgreSQL.
    var changeCount: String?
    // The statements for what belongs to the database and not to its tables, such as its character
    // set. {database} stands for its name.
    var settings: [String] = []
    var serverVersion: String?
    var notice: String?
    // The name of the database in the archive of MongoDB, and its collections.
    var mongoDBDatabase: String?
    var mongoDBCollections: [MongoDBCollection]?
}

// Saves a database of MySQL or MariaDB for a restore point or an export, and loads it again.
struct MySQLPoint: Sendable {
    static let dumpFile = "database.sql.gz"
    static let floatFile = "exact-floats.sql.gz"
    static let lastLine = "-- Dump completed"

    let tools: DatabaseTools
    let client: DatabaseClient
    let command: URL
    let work: URL

    struct Facts: Sendable {
        let characterSet: String
        let comment: String?
        let version: String
        let brokenViews: [String]
    }

    func facts(of database: String) async throws -> Facts {
        let isMariaDB = tools.kind == .mariadb
        let name = SQLName.string(database)
        let comment = isMariaDB ? "SCHEMA_COMMENT" : "''"

        // The answer loses the empty values at its end. So the version comes last.
        guard let row = try await client.rows("SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME, \(comment), VERSION() FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(name)").first, row.count == 4 else {
            throw RuntimeError.unsupported("\(tools.id) has no database \(database).")
        }

        return Facts(
            characterSet: "CHARACTER SET \(row[0]) COLLATE \(row[1])",
            comment: isMariaDB && !row[2].isEmpty ? Self.unescaped(row[2]) : nil,
            version: row[3],
            brokenViews: try await Self.brokenViews(of: database, on: client)
        )
    }

    // The comment of a view that does not work says so. mysqldump stops at such a view. MariaDB opens
    // the view, and finds the problem, only for a query that also asks for TABLE_ROWS.
    static func brokenViews(of database: String, on client: DatabaseClient) async throws -> [String] {
        try await client.rows("SELECT TABLE_NAME, TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLName.string(database)) AND TABLE_TYPE = 'VIEW' AND TABLE_COMMENT LIKE '%references invalid%' ORDER BY TABLE_NAME")
            .compactMap(\.first)
            .map(unescaped)
    }

    // The client writes a tab, a line end and a backslash of a value as \t, \n and \\.
    static func unescaped(_ value: String) -> String {
        var result = ""
        var isEscaped = false

        for character in value {
            guard isEscaped else {
                if character == "\\" {
                    isEscaped = true
                } else {
                    result.append(character)
                }

                continue
            }

            switch character {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "0": result.append("\0")
            default: result.append(character)
            }

            isEscaped = false
        }

        return result
    }

    // result is what the user gets, for example "this file".
    static func notice(ofBrokenViews views: [String], database: String, result: String) -> String? {
        guard let first = views.first else {
            return nil
        }

        return views.count == 1
            ? "The view \(first) is not in \(result), because it does not work in \(database) either. All tables are there."
            : "\(Count.text(views.count, "view")) are not in \(result), because they do not work in \(database) either: \(views.joined(separator: ", ")). All tables are there."
    }

    // Writes the dump and the exact FLOAT values into the folder.
    func save(_ database: String, into folder: URL, observer: (@Sendable (Data) -> Void)?) async throws -> PointContent {
        let facts = try await facts(of: database)
        var content = PointContent(file: Self.dumpFile, serverVersion: facts.version, notice: Self.notice(ofBrokenViews: facts.brokenViews, database: database, result: "this restore point"))

        content.settings = ["ALTER DATABASE {database} \(facts.characterSet)"]

        if let comment = facts.comment {
            content.settings.append("ALTER DATABASE {database} COMMENT \(SQLName.string(comment))")
        }

        let plan = DumpPackPlan(firstLine: "ALTER DATABASE \(facts.characterSet);", lastLine: Self.lastLine)
        try await write(database, facts: facts, plan: plan, to: folder.appending(path: Self.dumpFile), observer: observer)

        if try await saveExactFloats(of: database, to: folder.appending(path: Self.floatFile)) {
            content.exactFloats = Self.floatFile
        }

        return content
    }

    // A file that loads on another server. Its first line gives the database its character set.
    func export(_ database: String, to file: URL, compresses: Bool, observer: (@Sendable (Data) -> Void)?) async throws -> String? {
        let facts = try await facts(of: database)
        let plan = DumpPackPlan(compresses: compresses, isForOtherServers: true, lastLine: Self.lastLine)

        try await write(database, facts: facts, plan: plan, to: file, observer: observer)
        return Self.notice(ofBrokenViews: facts.brokenViews, database: database, result: "this file")
    }

    // A file for the trash. Nobody reads a message about it, so the file itself names the views that it
    // does not have.
    func dump(_ database: String, to file: URL, observer: (@Sendable (Data) -> Void)?) async throws {
        let facts = try await facts(of: database)
        let missing = facts.brokenViews.map { "-- Nexus left out the view \($0.replacing("\n", with: " ")), because it did not work.\n" }.joined()
        let plan = DumpPackPlan(firstLine: "\(missing)ALTER DATABASE \(facts.characterSet);", lastLine: Self.lastLine)

        try await write(database, facts: facts, plan: plan, to: file, observer: observer)
    }

    private func write(_ database: String, facts: Facts, plan: DumpPackPlan, to file: URL, observer: (@Sendable (Data) -> Void)?) async throws {
        try await DumpFile.write(dumpCommand(database, without: facts.brokenViews), plan: plan, command: command, to: file, observer: observer) {
            DumpFile.quietText(tools.dump.lastPathComponent, database: database, more: ", or an event of \(database) has ;; in its text")
        }
    }

    // For a dump of any server, also one of another version. The dump does not have the views.
    static func dumpArguments(for client: DatabaseClient, of database: String, without views: [String]) -> [String] {
        let arguments = [
            "--defaults-file=\(client.options.path(percentEncoded: false))",
            "--single-transaction",
            "--routines",
            "--events",
            "--triggers",
            "--no-tablespaces",
            "--hex-blob",
            // A table with DEFAULT NEXTVAL(...) of MariaDB does not load between LOCK TABLES.
            "--skip-add-locks",
            "--max-allowed-packet=1G",
            "--default-character-set=utf8mb4",
        ] + views.map { "--ignore-table=\(database).\($0)" }

        // A MySQL dump of a server without GTIDs or histograms, such as MariaDB, fails without
        // these two settings.
        return client.tools.kind == .mysql ? arguments + ["--set-gtid-purged=OFF", "--column-statistics=0"] : arguments
    }

    func dumpCommand(_ database: String, without views: [String] = [], more: [String] = []) -> Command {
        let history = tools.kind == .mariadb ? ["--dump-history"] : []

        return Command(executable: tools.dump, arguments: Self.dumpArguments(for: client, of: database, without: views) + history + more + [database])
    }

    // MARK: FLOAT

    private struct FloatTable {
        // HEX gives a DOUBLE as a whole number. A text or a blob needs a length in a key, and so does a
        // long VARCHAR: a key has at most 3072 bytes.
        private static let typesWithoutExactKey: Set<String> = [
            "float", "double", "tinytext", "text", "mediumtext", "longtext", "tinyblob", "blob", "mediumblob", "longblob",
        ]
        private static let longestKey = 3000

        let name: String
        var keys: [(name: String, type: String, bytes: Int)] = []

        var hasExactKey: Bool {
            !keys.isEmpty && !keys.contains { Self.typesWithoutExactKey.contains($0.type) } && keys.map(\.bytes).reduce(0, +) <= Self.longestKey
        }

        var floats: [String] = []
        // ON UPDATE CURRENT_TIMESTAMP would change these columns.
        var timestamps: [String] = []
    }

    // A dump writes a FLOAT with 6 digits: 16777216 becomes 16777200. So the file gets the exact value
    // of each row whose text gives another number. A table without a primary key has no way to find
    // the row again, and a table with a history would get new rows in it.
    private func saveExactFloats(of database: String, to file: URL) async throws -> Bool {
        let tables = try await floatTables(of: database)

        guard !tables.isEmpty else {
            return false
        }

        var hasRows = false

        for (number, table) in tables.enumerated() {
            let helper = "nexus_floats_\(number + 1)"
            let script = work.appending(path: "\(helper).sh")

            guard try await client.query("SELECT EXISTS(SELECT 1 FROM \(SQLName.quoted(table.name)) t WHERE \(Self.loses(table)))", database: database) == "1" else {
                continue
            }

            hasRows = true
            try Data(Self.floatScript.utf8).write(to: script)

            try await CommandRunner.run(Command(
                executable: URL(filePath: "/bin/bash"),
                arguments: [
                    script.path(percentEncoded: false), file.path(percentEncoded: false), Self.helperTable(helper, table), "INSERT INTO `\(helper)` VALUES", Self.update(helper, table),
                    tools.client.path(percentEncoded: false), "--defaults-file=\(client.options.path(percentEncoded: false))", "-N", "-B", "-r", "--quick", "-e", Self.floatRows(table), database,
                ],
                name: tools.client.lastPathComponent
            ))
        }

        return hasRows
    }

    // Adds one gzip part for each table. 2,000 rows go into one INSERT.
    private static let floatScript = #"""
        set -o pipefail
        file="$1"; create="$2"; insert="$3"; update="$4"; shift 4
        { printf '%s;\n' "$create"
          "$@" | LC_ALL=C /usr/bin/awk -v insert="$insert" 'NR % 2000 == 1 { if (NR > 1) print ";"; printf "%s\n%s", insert, $0; next } { printf ",\n%s", $0 } END { if (NR) print ";" }' || exit 1
          printf '%s;\n' "$update"
        } | /usr/bin/gzip -1 >> "$file"
        """#

    private func floatTables(of database: String) async throws -> [FloatTable] {
        let name = SQLName.string(database)
        let rows = try await client.rows("""
            SELECT c.TABLE_NAME, c.COLUMN_NAME, c.DATA_TYPE, c.COLUMN_KEY, IF(c.EXTRA LIKE '%on update%', 1, 0), IF(c.EXTRA LIKE '%GENERATED%' AND c.EXTRA NOT LIKE '%DEFAULT_GENERATED%', 1, 0), IFNULL(c.NUMERIC_SCALE, '-'), IFNULL(c.CHARACTER_OCTET_LENGTH, 0) \
            FROM information_schema.COLUMNS c JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME \
            WHERE c.TABLE_SCHEMA = \(name) AND t.TABLE_TYPE = 'BASE TABLE' \
            AND EXISTS (SELECT 1 FROM information_schema.COLUMNS f WHERE f.TABLE_SCHEMA = c.TABLE_SCHEMA AND f.TABLE_NAME = c.TABLE_NAME AND f.DATA_TYPE = 'float') \
            ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
            """)
        var tables: [FloatTable] = []

        for row in rows where row.count == 8 {
            let table = Self.unescaped(row[0])
            let column = Self.unescaped(row[1])

            if tables.last?.name != table {
                tables.append(FloatTable(name: table))
            }

            let last = tables.count - 1

            if row[3] == "PRI" {
                tables[last].keys.append((column, row[2], Int(row[7]) ?? .max))
            } else if row[2] == "float", row[5] == "0", row[6] == "-" {
                tables[last].floats.append(column)
            } else if row[4] == "1" {
                tables[last].timestamps.append(column)
            }
        }

        return tables.filter { $0.hasExactKey && !$0.floats.isEmpty }
    }

    // The number of the text is another FLOAT than the number of the row.
    private static func loses(_ table: FloatTable) -> String {
        table.floats.map { name in
            let column = "t.\(SQLName.quoted(name))"
            return "(\(column) IS NOT NULL AND \(column) <> CAST(CONCAT(\(column)) AS FLOAT))"
        }.joined(separator: " OR ")
    }

    private static func floatRows(_ table: FloatTable) -> String {
        let keys = table.keys.map { key in
            let column = "t.\(SQLName.quoted(key.name))"

            return ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal"].contains(key.type) ? column : "CONCAT('0x', HEX(\(column)))"
        }
        let values = table.floats.flatMap { name in
            let column = "t.\(SQLName.quoted(name))"
            return ["IFNULL(QUOTE(CONCAT(\(column))), 'NULL')", "IFNULL(CONCAT(\(column) + 0e0), 'NULL')"]
        }

        return "SELECT CONCAT('(', CONCAT_WS(',', \((keys + values).joined(separator: ", "))), ')') FROM \(SQLName.quoted(table.name)) t WHERE \(loses(table))"
    }

    private static func helperTable(_ helper: String, _ table: FloatTable) -> String {
        let keys = table.keys.enumerated().map { "t.\(SQLName.quoted($1.name)) AS k\($0)" }
        let values = table.floats.indices.map { "CAST(NULL AS CHAR(40)) AS t\($0), CAST(NULL AS DOUBLE) AS e\($0)" }
        let primary = table.keys.indices.map { "k\($0)" }.joined(separator: ", ")

        return "CREATE TABLE `\(helper)` (PRIMARY KEY (\(primary))) SELECT \((keys + values).joined(separator: ", ")) FROM \(SQLName.quoted(table.name)) t LIMIT 0"
    }

    // A row can have changed between the dump and this file. So only a value with the same text gets
    // its exact number.
    private static func update(_ helper: String, _ table: FloatTable) -> String {
        let keys = table.keys.enumerated().map { "t.\(SQLName.quoted($1.name)) = h.k\($0)" }.joined(separator: " AND ")
        let values = table.floats.enumerated().map { index, name in
            let column = "t.\(SQLName.quoted(name))"
            return "\(column) = IF(CONCAT(\(column)) = h.t\(index), h.e\(index), \(column))"
        }
        let kept = table.timestamps.map { "t.\(SQLName.quoted($0)) = t.\(SQLName.quoted($0))" }

        return "UPDATE \(SQLName.quoted(table.name)) t JOIN `\(helper)` h ON \(keys) SET \((values + kept).joined(separator: ", "));\nDROP TABLE `\(helper)`"
    }
}

// Writes the output of a dump program to a file through nexus pack-dump. The file gets its name only
// when it is complete.
enum DumpFile {
    static let quietLimit: Duration = .seconds(120)
    static let quietLimitText = "2 minutes"

    static func quietText(_ program: String, database: String, more: String = "") -> String {
        "\(program) wrote nothing for \(quietLimitText), so Nexus stopped it. A program can hold a lock on \(database)\(more)."
    }

    static func write(_ dump: Command, plan: DumpPackPlan, command: URL, to file: URL, observer: (@Sendable (Data) -> Void)?, quiet: @escaping @Sendable () -> String) async throws {
        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        guard FileManager.default.createFile(atPath: partial.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write into \(file.deletingLastPathComponent().path(percentEncoded: false)).")
        }

        let packer = Command(executable: command, arguments: ["pack-dump", "--plan", String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)], name: "nexus pack-dump")
        let watch = QuietWatch(limit: quietLimit)

        try await watch.run(quiet: quiet) {
            try await CommandRunner.pipe(dump, into: packer, writingTo: partial) { data in
                watch.sawBytes()
                observer?(data)
            }
        }

        try place(partial, at: file)
    }

    // Takes the place of an older file with this name in one step. So the older one stays until the new
    // one is complete.
    static func place(_ partial: URL, at file: URL) throws {
        guard rename(partial.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
            throw RuntimeError.unsupported("Nexus cannot write \(file.path(percentEncoded: false)): \(String(cString: strerror(errno))).")
        }
    }

    static func copy(_ source: URL, to file: URL) throws {
        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.copyItem(at: source, to: partial)
        try place(partial, at: file)
    }
}
