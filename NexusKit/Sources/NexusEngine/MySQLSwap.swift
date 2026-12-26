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
// middle (LateTable has the exception). A table with a trigger cannot move. So the triggers go first and come back after it.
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
        let lateTables: [LateTable]
        var movedKeys: [MySQLMovedKey]?
        // The old tables are in place again, and only the helper databases must go. Without them, the
        // server looks the same as after a complete swap.
        var isUndone: Bool?
    }

    // MySQL moves all tables of one RENAME TABLE or none, but only when each one is InnoDB. The first
    // table of another engine, such as MyISAM or MEMORY, makes it commit each move by itself. So these
    // tables move in a second statement. After a stop between the two, finish moves the rest.
    // MariaDB has a log of its own for this, and it covers each engine.
    struct LateTable: Codable, Sendable, Equatable {
        let name: String
        // It is in live, and goes to old.
        let leaves: Bool
        // It is in new, and goes to live.
        let arrives: Bool
    }

    // This table moves from new to old in the same statement as the others. Its place tells whether
    // the tables moved.
    static let mark = "nexus_mark"
    private static let oldView = "nexus_old_view_"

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

    // For a database that the client of the server loaded. A table with a trigger cannot move, and an event
    // could run there.
    func takeObjects(of database: String) async throws -> [SQLObject] {
        let objects = try await objects(of: database)
        let script = ObjectScript(objects)
        let drops = script.names(of: .trigger).map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0))" } + script.names(of: .event).map { "DROP EVENT IF EXISTS \(SQLName.quoted($0))" }

        if !drops.isEmpty {
            try await client.query(drops.joined(separator: "; "), database: database)
        }

        return objects
    }

    // A view cannot take the name of a table that stays. The name of a trigger is unique in its database,
    // so a trigger of the file would remove the one of a table that stays.
    func checkNames(of objects: [SQLObject], live: String, replaced: [String]) async throws {
        let script = ObjectScript(objects)
        let views = Set(script.names(of: .view).map { $0.lowercased() })
        let newTriggers = Set(script.names(of: .trigger).map { $0.lowercased() })
        let leaving = Set(replaced.map { $0.lowercased() })

        if !views.isEmpty, let table = try await tables(of: live).first(where: { views.contains($0.lowercased()) && !leaving.contains($0.lowercased()) }) {
            throw RuntimeError.unsupported("The file has a view with the name \(table), and \(live) has a table with that name. Remove or rename the table first.")
        }

        if !newTriggers.isEmpty, let trigger = try await triggers(of: live).first(where: { newTriggers.contains($0.name.lowercased()) && !leaving.contains($0.table.lowercased()) }) {
            throw RuntimeError.unsupported("The file has a trigger with the name \(trigger.name), and the table \(trigger.table) of \(live) has a trigger with that name. Remove or rename that trigger first.")
        }
    }

    // The note must be on the disk before this. Returns a text about the objects that do not work.
    func run(_ note: Note) async throws -> String? {
        try await client.query("CREATE DATABASE IF NOT EXISTS \(SQLName.quoted(note.old))")
        try await client.query("CREATE TABLE IF NOT EXISTS \(SQLName.quoted(Self.mark)) (id INT PRIMARY KEY)", database: note.new)

        do {
            try await runScript(try await movingScript(note), in: note.live)
        } catch CommandError.failed(_, _, let output) where output.contains("Lock wait timeout") {
            throw RuntimeError.unsupported("Another program holds a lock on a table of \(note.live) for longer than \(lockSeconds) seconds, for example an open transaction. Nothing changed in \(note.live). Stop that program, and try again.")
        }

        return try await finish(note)
    }

    enum End: Sendable, Equatable {
        // The database has its old tables, triggers and views.
        case undone
        // The database has the new ones. problem is about the objects that do not work.
        case moved(problem: String?)
    }

    // After an error, or after a stop of nexusd or of the server. The tables moved all or not at all.
    // Without the mark, the swap did not begin yet, or it was complete. finish removes the new
    // database first. So the new database is there only when the swap did not begin. write puts the
    // changed note on the disk.
    func recover(_ note: Note, write: (Note) throws -> Void) async throws -> End {
        try await waitForStatements(of: note)

        guard note.isUndone != true else {
            return try await dropHelpers(of: note)
        }

        switch try await placeOfMark(note) {
        case .old:
            return .moved(problem: try await finish(note))
        case nil where try await !client.exists(note.new):
            return .moved(problem: nil)
        case .new:
            try await undo(note)
        case nil:
            break
        }

        var undone = note
        undone.isUndone = true
        try write(undone)
        return try await dropHelpers(of: undone)
    }

    private func dropHelpers(of note: Note) async throws -> End {
        try await drop(note.new)
        try await drop(note.old)
        return .undone
    }

    // The server goes on with a statement after its client stopped. The place of the mark is certain
    // only after that.
    private func waitForStatements(of note: Note) async throws {
        for _ in 1...600 {
            let running = try await client.query("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND (INSTR(INFO, '\(note.old)') > 0 OR INSTR(INFO, '\(note.new)') > 0)")

            guard running != "0" else {
                return
            }

            try await Task.sleep(for: .milliseconds(100))
        }

        throw RuntimeError.unsupported("\(tools.id) still moves the tables of \(note.live).")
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
        let leaving = Set(going.map { $0.lowercased() })
        let triggers = try await triggers(of: note.live).filter { leaving.contains($0.table.lowercased()) }.map(\.name)
        let arriving = ObjectScript(note.newObjects)

        // A table cannot take the name of a view. A view cannot move to another database, but it can get
        // another name. finish then removes it. The disk of a Mac does not tell Orders from orders.
        let newNames = Set(new.map { $0.lowercased() })
        let views = try await existingObjects(of: note.live).filter { $0.kind == .view && newNames.contains($0.name.lowercased()) }.map(\.name)

        let late = Set(note.lateTables.map(\.name))
        let moves = views.enumerated().map { "\(Self.place(note.live, $1)) TO \(Self.place(note.live, "\(Self.oldView)\($0)"))" }
            + going.filter { !late.contains($0) }.map { "\(Self.place(note.live, $0)) TO \(Self.place(note.old, $0))" }
            + new.filter { $0 != Self.mark && !late.contains($0) }.map { "\(Self.place(note.new, $0)) TO \(Self.place(note.live, $0))" }
            + ["\(Self.place(note.new, Self.mark)) TO \(Self.place(note.old, Self.mark))"]
        let lateMoves = Self.moves(of: note.lateTables, note, leaves: \.leaves, arrives: \.arrives)
        // A file can have a key to a table that no database has. finish makes that key.
        let staying = Dictionary(live.filter { !leaving.contains($0.lowercased()) }.map { ($0.lowercased(), $0) }) { first, _ in first }
        let keys = (note.movedKeys ?? []).filter { $0.parentArrives || staying[$0.parent.lowercased()] != nil }
        // The two ends of a key between tables that both arrive have a lock already.
        let ends = Set(keys.filter { !$0.arrives || !$0.parentArrives }.map { key in
            key.arrives ? Self.place(note.live, staying[key.parent.lowercased()] ?? key.parent) : Self.place(key.database, key.table)
        }).sorted()

        var script = "SET SESSION lock_wait_timeout = \(lockSeconds);\n"

        if tools.kind == .mysql {
            let locks = (going + views).map { Self.place(note.live, $0) } + new.map { Self.place(note.new, $0) } + ends
            script += Self.lock(locks)
        } else if !ends.isEmpty {
            // MariaDB cannot keep this lock during the rename. But a table that another program holds then
            // stops the import before the first change.
            script += Self.lock(ends) + "UNLOCK TABLES;\n"
        }

        script += triggers.map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined()
        script += Self.rename(moves) + Self.rename(lateMoves)
        script += keyScript(keys.map { ($0, true) }, live: note.live)

        // finish makes the triggers again when this part does not run. So each one drops first.
        let again = arriving.names(of: .trigger).map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined()
        return [Data((script + again).utf8), arriving.triggers(), Data((tools.kind == .mysql ? "UNLOCK TABLES;\n" : "").utf8)]
    }

    private static func lock(_ places: [String]) -> String {
        "LOCK TABLES \(places.map { "\($0) WRITE" }.joined(separator: ", "));\n"
    }

    private static func rename(_ moves: [String]) -> String {
        moves.isEmpty ? "" : "RENAME TABLE \(moves.joined(separator: ",\n"));\n"
    }

    // All tables leave before the first one arrives, because Orders can take the place of orders.
    private static func moves(of tables: [LateTable], _ note: Note, leaves: (LateTable) -> Bool, arrives: (LateTable) -> Bool) -> [String] {
        tables.filter(leaves).map { "\(place(note.live, $0.name)) TO \(place(note.old, $0.name))" }
            + tables.filter(arrives).map { "\(place(note.new, $0.name)) TO \(place(note.live, $0.name))" }
    }

    func lateTables(live: String, new: String, onlyTables: [String]?) async throws -> [LateTable] {
        guard tools.kind == .mysql else {
            return []
        }

        let all = try await engines(of: live)
        let leaving = onlyTables.map { only in all.filter { Set(only).contains($0.key) } } ?? all
        let arriving = try await engines(of: new)

        // Orders cannot arrive before orders leaves, so the two move in the same statement.
        let late = Set((Array(leaving) + Array(arriving)).filter { $0.value != "InnoDB" }.map { $0.key.lowercased() })

        return Set(leaving.keys).union(arriving.keys).filter { late.contains($0.lowercased()) }.sorted().map { name in
            LateTable(name: name, leaves: leaving[name] != nil, arrives: arriving[name] != nil)
        }
    }

    private func engines(of database: String) async throws -> [String: String] {
        let rows = try await client.rows("SELECT TABLE_NAME, COALESCE(ENGINE, '-') FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLName.string(database)) AND TABLE_TYPE = 'BASE TABLE'")

        return Dictionary(rows.filter { $0.count == 2 }.map { (MySQLPoint.unescaped($0[0]), $0[1]) }) { first, _ in first }
    }

    // What a stop left between the first RENAME TABLE and the end of the second one. finish removes the
    // new database only after all moves. After that, a table that is not in old did move: a stop in the
    // middle of DROP DATABASE leaves old without its tables of other engines than InnoDB.
    private func moveLateTables(_ note: Note) async throws {
        guard !note.lateTables.isEmpty, try await client.exists(note.new) else {
            return
        }

        let old = Set(try await tables(of: note.old))
        let new = Set(try await tables(of: note.new))
        let live = Set(try await tables(of: note.live))

        let moves = Self.moves(
            of: note.lateTables,
            note,
            leaves: { $0.leaves && !old.contains($0.name) && live.contains($0.name) },
            arrives: { $0.arrives && new.contains($0.name) }
        )

        if !moves.isEmpty {
            try await runScript([Data("SET SESSION lock_wait_timeout = \(lockSeconds);\n\(Self.rename(moves))".utf8)], in: note.live)
        }
    }

    // Everything after the move. It can run again after a stop.
    private func finish(_ note: Note) async throws -> String? {
        try await moveLateTables(note)

        var problems: [String] = []
        let keys = try await keyScript(note)

        if !keys.isEmpty {
            let script = [Data("SET SESSION lock_wait_timeout = \(lockSeconds);\n\(keys)".utf8)]

            do {
                try await runScript(script, in: note.live)
            } catch CommandError.failed(_, _, let output) where !output.contains("Lock wait timeout") {
                problems.append("Not every foreign key to the tables of the file works: \(ErrorDetails.summary(of: output))")
                try? await runScript(script, in: note.live, goesOn: true)
            }
        }

        let arriving = ObjectScript(note.newObjects)
        let leaving = ObjectScript(note.oldObjects)
        let existing = try await existingObjects(of: note.live)
        var script = Data()

        let missing = Set(arriving.names(of: .trigger)).subtracting(try await triggers(of: note.live).map(\.name))

        if !missing.isEmpty {
            script += Data(arriving.names(of: .trigger).map { "DROP TRIGGER IF EXISTS \(SQLName.quoted($0));\n" }.joined().utf8)
            script += arriving.triggers()
        }

        // A routine with the same text stays, because its rights would go with it.
        let unchanged = Set(existing.filter { object in
            object.kind != .view && arriving.statement(object.kind, object.name) != nil && arriving.statement(object.kind, object.name) == leaving.statement(object.kind, object.name)
        }.map { ObjectScript.key($0.kind, $0.name) })

        // An import that replaces some tables keeps the other objects.
        for object in existing where arriving.statement(object.kind, object.name) == nil {
            if note.onlyTables == nil || object.kind == .view && object.name.hasPrefix(Self.oldView) {
                script += Data("DROP \(object.kind.rawValue.uppercased()) IF EXISTS \(SQLName.quoted(object.name));\n".utf8)
            }
        }

        for object in existing where object.kind != .view && arriving.statement(object.kind, object.name) != nil && !unchanged.contains(ObjectScript.key(object.kind, object.name)) {
            script += Data("DROP \(object.kind.rawValue.uppercased()) IF EXISTS \(SQLName.quoted(object.name));\n".utf8)
        }

        script += arriving.others(existingViews: Set(existing.filter { $0.kind == .view }.map(\.name)), unchanged: unchanged)
        script += Data(note.settings.map { "\($0.replacing("{database}", with: SQLName.quoted(note.live)));\n" }.joined().utf8)

        // The tables are in place. So a view or a routine that the server refuses must not stop the rest.
        do {
            try await runScript([script], in: note.live)
        } catch CommandError.failed(_, _, let output) {
            problems.append("Not every view, trigger or routine of \(note.live) works: \(ErrorDetails.summary(of: output))")
            try? await runScript([script], in: note.live, goesOn: true)
        }

        // The mark is in the old one. So that one goes last.
        try await drop(note.new)
        try await drop(note.old)
        return problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    // MARK: What a database has

    static func place(_ database: String, _ table: String) -> String {
        "\(SQLName.quoted(database)).\(SQLName.quoted(table))"
    }

    private func names(_ sql: String) async throws -> [String] {
        try await client.rows(sql).compactMap(\.first).map(MySQLPoint.unescaped)
    }

    // A sequence of MariaDB moves as a table does.
    func tables(of database: String) async throws -> [String] {
        try await names("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(SQLName.string(database)) AND TABLE_TYPE NOT IN ('VIEW', 'SYSTEM VIEW') ORDER BY TABLE_NAME")
    }

    private func triggers(of database: String) async throws -> [(name: String, table: String)] {
        let rows = try await client.rows("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = \(SQLName.string(database))")
        return rows.filter { $0.count == 2 }.map { $0.map(MySQLPoint.unescaped) }.map { ($0[0], $0[1]) }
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
