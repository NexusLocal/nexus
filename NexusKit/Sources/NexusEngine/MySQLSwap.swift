import Foundation
import NexusConfig
import NexusCore
import NexusRuntime
import NexusSQL
import NexusSupervisor

// The databases that Nexus makes next to the ones of the user: a load that is not complete yet, the old
// tables after a swap, and a restore point of PostgreSQL. No list of Nexus shows them.
enum HelperDatabase {
    enum Kind: String, CaseIterable {
        case new = "nexus_new_"
        case old = "nexus_old_"
        case point = "nexus_point_"
    }

    static func name(_ kind: Kind, id: String) -> String {
        "\(kind.rawValue)\(id)"
    }

    static func newID() -> String {
        String(format: "%08x", UInt32.random(in: 1 ... .max))
    }

    static func isHelper(_ name: String) -> Bool {
        Kind.allCases.contains { kind in
            name.hasPrefix(kind.rawValue) && name.count == kind.rawValue.count + 8 && name.dropFirst(kind.rawValue.count).allSatisfy(\.isHexDigit)
        }
    }
}

// Puts the tables of a new database in the place of the tables of the database of a site, with one
// RENAME TABLE. MySQL and MariaDB move all tables or none, also after a stop of the server in the
// middle. A table with a trigger cannot move. So the triggers go first and come back after it.
// Views, routines and events cannot move at all, so the restore point makes them again.
//
// MySQL does the triggers and the tables under one lock. So a site never writes a row without its
// trigger. MariaDB refuses a rename under a lock.
struct MySQLSwap: Sendable {
    // What the swap needs to go on or to go back after a stop of nexusd or of the server. It is on the
    // disk before the first change.
    struct Note: Codable, Sendable, Equatable {
        static let file = "swap.json"

        let instance: String
        let live: String
        let new: String
        let old: String
        // nil: all tables of live go away. Else only these tables, for an import that replaces the
        // tables of the dump.
        let onlyTables: [String]?
        let settings: [String]
        // The objects of live before the swap, and the objects of the dump.
        let oldObjects: [SQLObject]
        let newObjects: [SQLObject]
    }

    // This table moves from new to old in the same statement as the others. Its place tells whether
    // the tables moved.
    static let mark = "nexus_mark"

    let tools: DatabaseTools
    let client: DatabaseClient
    let command: URL
    let work: URL
    var lockSeconds = 10

    // Loads need an empty database with the character set of the old one.
    func createDatabase(_ name: String, like live: String?) async throws {
        var characterSet = ""

        if let live {
            characterSet = " " + (try await MySQLPoint(tools: tools, client: client, command: command, work: work).facts(of: live).characterSet)
        }

        try await client.query("CREATE DATABASE \(SQLName.quoted(name))\(characterSet)")
    }

    func drop(_ name: String) async throws {
        // Without the check, MariaDB drops the tables one by one until a foreign key of another
        // database stops it.
        try await client.query("SET SESSION lock_wait_timeout = 60, foreign_key_checks = 0; DROP DATABASE IF EXISTS \(SQLName.quoted(name))")
    }

    // MARK: The swap

    // A foreign key of another database follows the old table and would then point to a table that
    // goes away.
    func checkForeignKeys(to live: String) async throws {
        let name = SQLName.string(live)
        let rows = try await client.rows("SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA = \(name) AND TABLE_SCHEMA <> \(name)")
        let others = rows.filter { $0.count == 2 && !HelperDatabase.isHelper($0[0]) }

        guard let first = others.first else {
            return
        }

        throw RuntimeError.unsupported("The table \(first[1]) of the database \(first[0]) has a foreign key to \(live). Nexus cannot replace \(live) then, because that foreign key would point to a table that goes away. Remove the foreign key first.")
    }

    // The text of the triggers, views, routines and events that a database has now.
    func objects(of database: String) async throws -> [SQLObject] {
        let point = MySQLPoint(tools: tools, client: client, command: command, work: work)
        let views = try await point.facts(of: database).brokenViews
        let dump = point.dumpCommand(database, without: views, more: ["--no-data", "--add-drop-trigger"])
        let file = work.appending(path: "objects-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }

        try await DumpFile.write(dump, plan: DumpPackPlan(compresses: false, lastLine: MySQLPoint.lastLine), command: command, to: file, observer: nil) {
            "\(dump.name) wrote nothing for \(DumpFile.quietLimitText), so Nexus stopped it. An event of \(database) can have ;; in its text."
        }

        var plan = SQLLoadPlan(client: "", optionsFile: "", database: "")
        plan.readsOnlyObjects = true

        return try await Task.detached { [plan] in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }

            do {
                return try SQLLoader(plan: plan, descriptor: handle.fileDescriptor).load().objects
            } catch let failure as SQLLoadFailure {
                throw RuntimeError.unsupported("Nexus cannot read the triggers and the routines of \(database). \(failure.text)")
            }
        }.value
    }

    // The note must be on the disk before this. Returns a text about the objects that do not work.
    func run(_ note: Note) async throws -> String? {
        try await client.query("CREATE DATABASE IF NOT EXISTS \(SQLName.quoted(note.old))")
        try await client.query("CREATE TABLE IF NOT EXISTS \(SQLName.quoted(Self.mark)) (id INT PRIMARY KEY)", database: note.new)

        do {
            try await runScript(try await movingScript(note), in: note.live)
        } catch {
            try await afterProblem(note, error: error)
        }

        return try await finish(note)
    }

    // The error can come before or after the tables moved. Before it, live gets its triggers back and
    // nothing changed.
    private func afterProblem(_ note: Note, error: any Error) async throws {
        guard try await placeOfMark(note) != .old else {
            return
        }

        try await undo(note)

        if case CommandError.failed(_, _, let output) = error, output.contains("Lock wait timeout") {
            throw RuntimeError.unsupported("Another program holds a lock on a table of \(note.live) for longer than \(lockSeconds) seconds, for example an open transaction. Nothing changed in \(note.live). Stop that program, and try again.")
        }

        throw error
    }

    // After a stop of nexusd or of the server. The tables moved all or not at all. Without the mark,
    // the swap did not begin yet, or it was ready and only the helper databases can still be there.
    func recover(_ note: Note) async throws {
        switch try await placeOfMark(note) {
        case .old:
            _ = try await finish(note)
            return
        case .new:
            try await undo(note)
        case nil:
            break
        }

        try await drop(note.new)
        try await drop(note.old)
    }

    private enum MarkPlace {
        case new
        case old
    }

    private func placeOfMark(_ note: Note) async throws -> MarkPlace? {
        let schemas = try await names("SELECT TABLE_SCHEMA FROM information_schema.TABLES WHERE TABLE_NAME = '\(Self.mark)' AND TABLE_SCHEMA IN (\(SQLName.string(note.old)), \(SQLName.string(note.new)))")

        if schemas.contains(note.old) {
            return .old
        }

        return schemas.contains(note.new) ? .new : nil
    }

    private func undo(_ note: Note) async throws {
        let script = ObjectScript(note.oldObjects)
        let names = script.names(of: .trigger)

        guard !names.isEmpty else {
            return
        }

        let drops = names.map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined()
        try await runScript([Data(drops.utf8), script.triggers()], in: note.live)
    }

    private func movingScript(_ note: Note) async throws -> [Data] {
        let live = try await tables(of: note.live)
        let new = try await tables(of: note.new)
        let going = note.onlyTables.map { only in live.filter(Set(only).contains) } ?? live
        let triggers = try await triggers(of: note.live, on: note.onlyTables)
        let arriving = ObjectScript(note.newObjects)

        let moves = going.map { "\(Self.place(note.live, $0)) TO \(Self.place(note.old, $0))" }
            + new.filter { $0 != Self.mark }.map { "\(Self.place(note.new, $0)) TO \(Self.place(note.live, $0))" }
            + ["\(Self.place(note.new, Self.mark)) TO \(Self.place(note.old, Self.mark))"]

        var script = "SET SESSION lock_wait_timeout = \(lockSeconds);\n"

        if tools.kind == .mysql {
            let locks = going.map { Self.place(note.live, $0) } + new.map { Self.place(note.new, $0) }
            script += "LOCK TABLES \(locks.map { "\($0) WRITE" }.joined(separator: ", "));\n"
        }

        script += triggers.map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined()
        script += "RENAME TABLE \(moves.joined(separator: ",\n"));\n"

        // finish makes the triggers again when this part does not run. So each one drops first.
        let again = arriving.names(of: .trigger).map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined()
        return [Data((script + again).utf8), arriving.triggers(), Data((tools.kind == .mysql ? "UNLOCK TABLES;\n" : "").utf8)]
    }

    // Everything after the move. It can run again after a stop.
    private func finish(_ note: Note) async throws -> String? {
        let arriving = ObjectScript(note.newObjects)
        let leaving = ObjectScript(note.oldObjects)
        let existing = try await existingObjects(of: note.live)
        var script = Data()

        let missing = Set(arriving.names(of: .trigger)).subtracting(try await triggers(of: note.live, on: nil))

        if !missing.isEmpty {
            script += Data(arriving.names(of: .trigger).map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined().utf8)
            script += arriving.triggers()
        }

        // A routine with the same text stays, because its rights would go with it.
        let unchanged = Set(existing.filter { object in
            object.kind != .view && arriving.statement(object.kind, object.name) != nil && arriving.statement(object.kind, object.name) == leaving.statement(object.kind, object.name)
        }.map { ObjectScript.key($0.kind, $0.name) })

        // An import that replaces some tables keeps the other objects.
        if note.onlyTables == nil {
            for object in existing where arriving.statement(object.kind, object.name) == nil {
                script += Data("DROP \(object.kind.rawValue.uppercased()) IF EXISTS \(SQLName.quoted(object.name));\n".utf8)
            }
        }

        for object in existing where object.kind != .view && arriving.statement(object.kind, object.name) != nil && !unchanged.contains(ObjectScript.key(object.kind, object.name)) {
            script += Data("DROP \(object.kind.rawValue.uppercased()) IF EXISTS \(SQLName.quoted(object.name));\n".utf8)
        }

        script += arriving.others(existingViews: Set(existing.filter { $0.kind == .view }.map(\.name)), unchanged: unchanged)
        script += Data(note.settings.map { "\($0.replacing("{database}", with: SQLName.quoted(note.live)));\n" }.joined().utf8)

        // The tables are in place. So a view or a routine that the server refuses must not stop the rest.
        var problem: String?

        do {
            try await runScript([script], in: note.live)
        } catch CommandError.failed(_, _, let output) {
            problem = "Not every view, trigger or routine of \(note.live) works: \(ErrorDetails.summary(of: output))"
            try? await runScript([script], in: note.live, goesOn: true)
        }

        try await drop(note.old)
        try await drop(note.new)
        return problem
    }

    // MARK: What a database has

    private static func place(_ database: String, _ table: String) -> String {
        "\(SQLName.quoted(database)).\(SQLName.quoted(table))"
    }

    private func names(_ sql: String) async throws -> [String] {
        try await client.rows(sql).compactMap(\.first).map(MySQLPoint.unescaped)
    }

    // A sequence of MariaDB moves as a table does.
    func tables(of database: String) async throws -> [String] {
        try await names("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLName.string(database)) AND TABLE_TYPE NOT IN ('VIEW', 'SYSTEM VIEW') ORDER BY TABLE_NAME")
    }

    private func triggers(of database: String, on tables: [String]?) async throws -> [String] {
        let rows = try await client.rows("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = \(SQLName.string(database))")

        return rows.filter { $0.count == 2 }.map { $0.map(MySQLPoint.unescaped) }.filter { row in
            tables?.contains(row[1]) ?? true
        }.map { $0[0] }
    }

    private struct Existing {
        let kind: SQLObject.Kind
        let name: String
    }

    private func existingObjects(of database: String) async throws -> [Existing] {
        let name = SQLName.string(database)
        let rows = try await client.rows("""
            SELECT 'view', TABLE_NAME FROM information_schema.VIEWS WHERE TABLE_SCHEMA = \(name) \
            UNION ALL SELECT LOWER(ROUTINE_TYPE), ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = \(name) \
            UNION ALL SELECT 'event', EVENT_NAME FROM information_schema.EVENTS WHERE EVENT_SCHEMA = \(name)
            """)

        return rows.filter { $0.count == 2 }.compactMap { row in
            SQLObject.Kind(rawValue: row[0]).map { Existing(kind: $0, name: MySQLPoint.unescaped(row[1])) }
        }
    }

    // The client keeps the comments in a routine only with --comments, and reads a backslash command
    // in a text only without --binary-mode.
    private func runScript(_ parts: [Data], in database: String, goesOn: Bool = false) async throws {
        let file = work.appending(path: "swap-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }

        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: parts.reduce(Data(), +), attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write \(file.path(percentEncoded: false)).")
        }

        try await CommandRunner.pipe(
            Command(executable: URL(filePath: "/bin/cat"), arguments: [file.path(percentEncoded: false)]),
            into: Command(
                executable: tools.client,
                arguments: ["--defaults-file=\(client.options.path(percentEncoded: false))", "-N", "-B", DatabaseConfig.plainDump, "--comments", "--default-character-set=utf8mb4", "--max-allowed-packet=1G"]
                    + (goesOn ? ["--force"] : []) + [database]
            )
        )
    }
}
