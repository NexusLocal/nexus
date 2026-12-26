import Foundation

// Loads a dump of MySQL or MariaDB into an empty database. It reads the file in the same way as the
// client of the server and keeps its order. Only an INSERT whose order does not matter goes over
// more connections. The rule by which it decides that is in docs/large-databases-test
// (results-mysql-mariadb.md, "THE RULE FOR THE LOADER").
public final class SQLLoader {
    private struct Mode {
        var readsBackslashAsText = false
        var readsDoubleQuotesAsName = false
        var characterSet = "utf8mb4"
        var checksForeignKeys = true
        var zeroGivesNumber = true
    }

    private struct Transaction {
        var isOpen = false
        var commitsByItself = true
        var hasRows = false
    }

    // A letter of such a character set can end in the byte of a backslash or a quote.
    private static let characterSets: Set<String> = [
        "utf8mb4", "utf8mb3", "utf8", "latin1", "latin2", "latin5", "latin7", "ascii", "binary", "cp1250", "cp1251", "cp1256", "cp1257",
        "cp850", "cp852", "cp866", "greek", "hebrew", "koi8r", "koi8u",
    ]

    private static let clientCommands: Set<String> = [
        "SOURCE", "SYSTEM", "TEE", "NOTEE", "CONNECT", "EDIT", "PAGER", "NOPAGER", "CHARSET", "REHASH", "STATUS", "CLEAR", "EGO", "GO",
        "EXIT", "QUIT", "RESETCONNECTION", "QUERY_ATTRIBUTES", "SSL_SESSION_DATA_PRINT",
    ]

    private static let statementsOfOneConnection: Set<String> = [
        "ROLLBACK", "SAVEPOINT", "PREPARE", "EXECUTE", "DEALLOCATE", "LOAD", "HANDLER", "XA", "RELEASE", "KILL", "SHUTDOWN", "INSTALL",
    ]

    private static let wordsOfOneConnection: Set<String> = ["TEMPORARY", "LAST_INSERT_ID", "FOUND_ROWS", "ROW_COUNT", "CONNECTION_ID", "GET_LOCK"]

    private static let objectWords: [String: SQLObject.Kind] = [
        "VIEW": .view, "TRIGGER": .trigger, "PROCEDURE": .procedure, "FUNCTION": .function, "EVENT": .event, "PACKAGE": .package,
    ]

    private let plan: SQLLoadPlan
    private let input: SQLInput
    private let control: ClientSession?
    private let queue: LoadQueue?
    private var report = SQLLoadReport()

    private var delimiter: [UInt8] = [Byte.semicolon]
    private var mode = Mode()
    private var transaction = Transaction()
    private var tables: [String: LoadTable] = [:]
    // A table outside the file, or statements that belong to no table.
    private let others = LoadTable(name: "")
    // The table whose indexes come after its rows, while its rows still come.
    private var large: LoadTable?
    private var hasForeignKeys = false
    private var savedSettings: Set<String> = []
    private var restoredSettings: Set<String> = []
    private var namesCharacterSet = false
    private var usedDatabase: String?
    // The last line that the tool of this dump writes.
    private var lastLine: String?
    private var hasLastLine = false

    public init(plan: SQLLoadPlan, descriptor: Int32) throws {
        self.plan = plan
        input = SQLInput(descriptor: descriptor)

        guard !plan.readsOnlyObjects else {
            control = nil
            queue = nil
            return
        }

        let connect = { @Sendable () throws(SQLLoadFailure) -> ClientSession in
            let session = try ClientSession(client: plan.client, optionsFile: plan.optionsFile, database: plan.database)
            try session.run(plan.sessionSQL.map { ClientSession.Statement($0) })
            return session
        }

        control = try connect()
        queue = LoadQueue(connections: plan.connections) { () throws(SQLLoadFailure) -> ClientSession in
            let session = try connect()
            try session.run(plan.rowSessionSQL.map { ClientSession.Statement($0) })
            return session
        }
    }

    public func load() throws -> SQLLoadReport {
        do {
            try readFile()
            try checkEnd()
            try settle()
            queue?.finish()
            control?.close()
        } catch {
            let failure = error as? SQLLoadFailure ?? .refused(String(describing: error))
            queue?.finish(because: failure)
            control?.stop()
            throw failure
        }

        report.changedRows = queue?.changedRows ?? []
        report.retries = queue?.retries ?? []
        return report
    }

    // MARK: The file

    private func readFile() throws {
        try askMode()
        try input.readMore()
        try checkEncoding()

        lastLine = DumpEnd.line(ofDumpWithStart: input.bytes.prefix(DumpEnd.startSize))

        while true {
            try queue?.check()
            try skipBlank()

            guard input.count > 0 else {
                break
            }

            if try readDelimiterLine() || readUseLine() || readInsert() {
                continue
            }

            try handle(try readStatement())
        }
    }

    private func scanner(_ bytes: UnsafeBufferPointer<UInt8>) -> SQLScanner {
        SQLScanner(bytes: bytes, delimiter: delimiter, readsBackslashAsText: mode.readsBackslashAsText, isWholeRest: input.isAtEnd)
    }

    private func checkEncoding() throws {
        let start = Array(input.bytes.prefix(3))

        guard !start.starts(with: [0xFF, 0xFE]), !start.starts(with: [0xFE, 0xFF]) else {
            throw SQLLoadFailure.needsUser("The file is UTF-16 text. Save it as UTF-8 first.")
        }

        if start == [0xEF, 0xBB, 0xBF] {
            input.drop(3)
        }
    }

    // Spaces and comments between two statements. mariadb-dump starts with a line that only its own
    // client knows: /*M!999999\- enable the sandbox mode */.
    private func skipBlank() throws {
        while true {
            guard input.count > 0 else {
                guard try input.readMore() else {
                    return
                }

                continue
            }

            let bytes = input.bytes

            if Byte.isSpace(bytes[0]) {
                input.drop(bytes.firstIndex { !Byte.isSpace($0) } ?? bytes.count)
                continue
            }

            if SQLScanner.isSandboxLine(bytes) {
                input.drop((bytes.firstIndex(of: Byte.newline) ?? bytes.count - 1) + 1)
                continue
            }

            switch scanner(bytes).comment(at: 0) {
            case .none:
                return
            case .ends(let end):
                noteLastLine(bytes)
                input.drop(end)
            case .needsMore:
                guard try input.readMore(max(SQLInput.step, input.count)) else {
                    throw SQLLoadFailure.incomplete("The file ends inside a comment.")
                }
            }
        }
    }

    // Duplicator can write a file for each table, and each one has the first and the last line.
    private func noteLastLine(_ comment: UnsafeBufferPointer<UInt8>) {
        guard lastLine == DumpEnd.duplicatorLine else {
            hasLastLine = hasLastLine || comment.starts(with: Array("-- \(DumpEnd.mysqlLine)".utf8))
            return
        }

        if comment.starts(with: Array("/* \(DumpEnd.duplicatorLine)".utf8)) {
            hasLastLine = true
        } else if comment.starts(with: Array(DumpEnd.duplicatorStart.utf8)) {
            hasLastLine = false
        }
    }

    // DELIMITER and USE are commands for the client. They end with their line.
    private func readDelimiterLine() throws -> Bool {
        guard let line = try clientLine(starting: "DELIMITER") else {
            return false
        }

        let words = line.text.split(whereSeparator: \.isWhitespace)

        guard words.count > 1 else {
            throw SQLLoadFailure.notUnderstood("A DELIMITER without a value.")
        }

        delimiter = Array(words[1].utf8)
        input.drop(line.length)
        return true
    }

    private func readUseLine() throws -> Bool {
        guard delimiter == [Byte.semicolon], let line = try clientLine(starting: "USE") else {
            return false
        }

        let end = scanner(input.bytes).endOfStatement(from: 0).map { min($0 + 1, line.length) } ?? line.length
        let statement = SQLStatement(Array(input.bytes[0..<end]))

        try noteDatabase(statement.identifier(1))
        input.drop(end)
        return true
    }

    private func clientLine(starting word: String) throws -> (text: String, length: Int)? {
        while true {
            let bytes = input.bytes
            let start = String(decoding: bytes.prefix(word.utf8.count), as: UTF8.self)

            guard start.uppercased() == word, bytes.count > word.utf8.count, Byte.isSpace(bytes[word.utf8.count]) || bytes[word.utf8.count] == Byte.backtick else {
                return nil
            }

            if let end = bytes.firstIndex(of: Byte.newline) {
                return (String(decoding: bytes[..<end], as: UTF8.self), end + 1)
            }

            guard try input.readMore() else {
                return (String(decoding: bytes, as: UTF8.self), bytes.count)
            }
        }
    }

    private func readStatement() throws -> SQLStatement {
        while true {
            let bytes = input.bytes

            if let end = scanner(bytes).endOfStatement(from: 0) {
                let statement = SQLStatement(Array(bytes[..<end]), delimiter: delimiter, readsBackslashAsText: mode.readsBackslashAsText)
                input.drop(end + delimiter.count)
                return statement
            }

            guard try input.readMore(max(SQLInput.step, bytes.count)) else {
                let rest = SQLStatement(Array(input.bytes.prefix(2000)))
                try checkClientCommand(rest)
                throw SQLLoadFailure.incomplete("The file ends inside a statement: \(rest.excerpt)")
            }
        }
    }

    private func checkEnd() throws {
        guard delimiter == [Byte.semicolon] else {
            throw SQLLoadFailure.incomplete("The file ends inside a procedure, a trigger or an event.")
        }

        if let lastLine, !hasLastLine {
            throw SQLLoadFailure.incomplete(DumpEnd.missingText(lastLine))
        }

        // Duplicator never sets its settings back.
        if lastLine != DumpEnd.duplicatorLine, let name = savedSettings.subtracting(restoredSettings).sorted().first {
            throw SQLLoadFailure.incomplete("The file changes a setting and does not set it back: \(name).")
        }

        guard !(transaction.isOpen || !transaction.commitsByItself) || !transaction.hasRows else {
            throw SQLLoadFailure.incomplete("The file ends inside a transaction.")
        }
    }

    // MARK: Rows

    private func readInsert() throws -> Bool {
        guard delimiter == [Byte.semicolon], input.bytes[0] | 0x20 == UInt8(ascii: "i") else {
            return false
        }

        while true {
            let bytes = input.bytes
            let scan = PlainInsert.scan(scanner(bytes), from: 0, zeroGivesNumber: mode.zeroGivesNumber, readsDoubleQuotesAsName: mode.readsDoubleQuotesAsName) { name, columns in
                counter(of: name, columns: columns)
            }

            switch scan {
            case .other:
                return false
            case .needsMore:
                guard try input.readMore(max(SQLInput.step, bytes.count)) else {
                    return false
                }
            case .plain(let insert):
                let sql = Array(bytes[..<(insert.end - 1)])
                input.drop(insert.end)
                try send(sql, insert)
                return true
            }
        }
    }

    private func counter(of name: String, columns: [String]?) -> PlainInsert.Counter {
        guard let table = tables[name.lowercased()], let counter = table.counter else {
            return .none
        }

        let index = (columns?.map { $0.lowercased() } ?? table.columns).firstIndex(of: counter)
        return index.map { .column($0) } ?? .missing
    }

    private func send(_ sql: [UInt8], _ insert: PlainInsert) throws {
        try checkText(sql, of: tables[insert.table.lowercased()])

        guard let queue else {
            return
        }

        transaction.hasRows = true
        report.inserts += 1

        guard let table = tables[insert.table.lowercased()], table.isKnown, !table.hasTrigger, !mode.checksForeignKeys || !hasForeignKeys else {
            try settle()
            report.waits += 1
            queue.note(try run(sql), of: insert.table)
            return
        }

        if insert.keepsFirstRow, table.hasLateUnique {
            try finishIndexes(of: table)
        }

        if insert.letsServerNumber || insert.keepsFirstRow, !table.needsOrder {
            try queue.wait(for: [table])
            table.needsOrder = true
        }

        if let large, large !== table {
            try finishIndexes(of: large)
            self.large = nil
        }

        if table.needsOrder {
            report.insertsInOrder += 1
        }

        try queue.send([ClientSession.Statement(sql)], to: table, inOrder: table.needsOrder)
    }

    // Duplicator writes the raw bytes of a binary column into a text.
    private func checkText(_ sql: [UInt8], of table: LoadTable? = nil) throws {
        guard !namesCharacterSet, mode.characterSet == "utf8mb4", lastLine != DumpEnd.duplicatorLine || table?.hasBinaryColumn != true, String(validating: sql, as: UTF8.self) == nil else {
            return
        }

        throw SQLLoadFailure.needsUser("The file has text that is not UTF-8, and it does not say its character set. Add a line at its start, for example: SET NAMES latin1;")
    }

    // MARK: Statements

    private func handle(_ statement: SQLStatement) throws {
        guard !statement.isEmpty else {
            return
        }

        guard !statement.bytes.prefix(200).contains(0) else {
            throw SQLLoadFailure.needsUser("The file is no plain text.")
        }

        try checkClientCommand(statement)

        let first = statement.word(0) ?? ""

        if first == "USE" {
            try noteDatabase(statement.identifier(1))
            return
        }

        if ["CREATE", "DROP", "ALTER"].contains(first), ["DATABASE", "SCHEMA"].contains(statement.word(1) ?? "") {
            try handleDatabase(statement, isAlter: first == "ALTER")
            return
        }

        if statement.hasNormalDelimiter {
            guard try !handleStatementOfConnection(statement, first: first) else {
                return
            }
        }

        if let object = object(in: statement) {
            try handleObject(object, statement)
            return
        }

        guard !plan.readsOnlyObjects else {
            if first == "SET" {
                try handleSetting(statement)
            }

            return
        }

        try checkDatabaseNames(statement, first: first)

        if first == "SET" {
            try handleSetting(statement)
            return
        }

        if first == "CREATE", statement.word(1) == "TABLE", try createTable(statement) {
            return
        }

        // The database is empty, so a DROP TABLE without IF EXISTS would stop the load.
        if first == "DROP", let name = droppedTable(statement), tables[name.lowercased()] == nil {
            try run(Array("DROP TABLE IF EXISTS \(SQLName.quoted(name))".utf8), delimiter: statement.delimiter)
            return
        }

        try runAlone(statement, first: first)
    }

    private func checkClientCommand(_ statement: SQLStatement) throws {
        let isCommand = statement.bytes.first { !Byte.isSpace($0) } == Byte.backslash
            || statement.word(0).map(Self.clientCommands.contains) == true && !statement.isSymbol(1, Byte.equals) && !statement.isSymbol(1, Byte.openParenthesis)

        if isCommand {
            throw SQLLoadFailure.needsUser("The file has a command for the client of the database, and Nexus does not run it: \(statement.excerpt)")
        }
    }

    // Returns true when the statement needs no other work: a lock, the begin or the end of a
    // transaction, or the keys of MyISAM.
    private func handleStatementOfConnection(_ statement: SQLStatement, first: String) throws -> Bool {
        if ["LOCK", "UNLOCK"].contains(first) || isKeySwitch(statement, first: first) {
            transaction.hasRows = false
            return true
        }

        if ["START", "BEGIN", "COMMIT"].contains(first) {
            transaction.isOpen = first != "COMMIT"
            transaction.hasRows = false
            return true
        }

        if Self.statementsOfOneConnection.contains(first) {
            throw SQLLoadFailure.notUnderstood("The statement \(first).")
        }

        if let word = statement.contains(anyOf: Self.wordsOfOneConnection), object(in: statement) == nil {
            throw SQLLoadFailure.notUnderstood("A statement with \(word), which needs its own connection.")
        }

        return false
    }

    private func isKeySwitch(_ statement: SQLStatement, first: String) -> Bool {
        first == "ALTER" && statement.tokens.count == 5 && ["ENABLE", "DISABLE"].contains(statement.word(3) ?? "") && statement.word(4) == "KEYS"
    }

    // A dump names its own database. Nexus chooses the database, so only the settings of an ALTER
    // DATABASE count. mysqldump writes such a line around a routine with another collation.
    private func handleDatabase(_ statement: SQLStatement, isAlter: Bool) throws {
        var index = statement.skipping(["IF", "NOT", "EXISTS"], from: 2)
        index = statement.skipping(["IF", "EXISTS"], from: index)

        let settingWords: Set<String> = ["CHARACTER", "DEFAULT", "CHARSET", "COLLATE", "COMMENT", "ENCRYPTION", "READ"]
        let hasName = !settingWords.contains(statement.word(index) ?? "")

        if hasName {
            try noteDatabase(statement.identifier(index))
            index += 1
        }

        guard isAlter, statement.tokens.indices.contains(index) else {
            return
        }

        let setting = Array("ALTER DATABASE ".utf8) + statement.bytes[statement.tokens[index].range.lowerBound...]
        try applySetting(converted(setting), delimiter: statement.delimiter, asksMode: false, kind: .databaseSetting)
    }

    private func noteDatabase(_ name: String?) throws {
        guard let name else {
            throw SQLLoadFailure.notUnderstood("A database without a name.")
        }

        if let usedDatabase, usedDatabase.lowercased() != name.lowercased() {
            throw SQLLoadFailure.needsUser("The file has more than one database: \(usedDatabase) and \(name). Nexus loads a file with one database.")
        }

        usedDatabase = name
    }

    // INSERT INTO other.orders would write into another database of the server.
    private func checkDatabaseNames(_ statement: SQLStatement, first: String) throws {
        let index: Int?

        switch first {
        case "INSERT", "REPLACE", "DELETE", "UPDATE", "TRUNCATE":
            let words: Set<String> = ["INTO", "FROM", "TABLE", "IGNORE", "LOW_PRIORITY", "DELAYED", "HIGH_PRIORITY", "QUICK"]
            index = statement.tokens.indices.dropFirst().first { !words.contains(statement.word($0) ?? "") }
        case "CREATE", "DROP", "ALTER", "RENAME":
            let kinds: Set<String> = ["TABLE", "SEQUENCE", "INDEX"]
            index = statement.tokens.indices.prefix(6).first { kinds.contains(statement.word($0) ?? "") }.map {
                statement.skipping(["IF", "EXISTS"], from: statement.skipping(["IF", "NOT", "EXISTS"], from: $0 + 1))
            }
        default:
            index = nil
        }

        guard let index, statement.isSymbol(index + 1, Byte.period), let database = statement.identifier(index) else {
            return
        }

        throw SQLLoadFailure.needsUser("The file writes into the database \(database) by its name. Nexus does not load such a file, because it can change another database: \(statement.excerpt)")
    }

    // MARK: Settings

    private func handleSetting(_ statement: SQLStatement) throws {
        let words = Set(statement.tokens.indices.compactMap { statement.word($0) })

        // This server never replicates, and a second import with the same value fails.
        guard !words.contains("GTID_PURGED"), !words.contains("SQL_LOG_BIN") else {
            return
        }

        guard !words.contains("GLOBAL"), !words.contains("PERSIST"), !words.contains("PERSIST_ONLY") else {
            try runAlone(statement, first: "SET")
            return
        }

        guard !words.contains("SELECT") else {
            throw SQLLoadFailure.notUnderstood("A SET with a SELECT.")
        }

        noteSavedSettings(statement)

        if words.contains("NAMES") || setsCharacterSet(statement) {
            namesCharacterSet = true
        }

        try applySetting(converted(statement.bytes), delimiter: statement.delimiter, asksMode: true)

        if words.contains("AUTOCOMMIT") {
            try noteAutocommit(statement)
        }
    }

    // SET @OLD_SQL_MODE=@@SQL_MODE at the start, and SET SQL_MODE=@OLD_SQL_MODE at the end.
    private func noteSavedSettings(_ statement: SQLStatement) {
        let tokens = statement.tokens

        for index in tokens.indices where statement.isSymbol(index, Byte.at) {
            guard let name = statement.word(index + 1), name.hasPrefix("OLD_"), index == 0 || !statement.isSymbol(index - 1, Byte.at) else {
                continue
            }

            let after = statement.isSymbol(index + 2, UInt8(ascii: ":")) ? index + 3 : index + 2

            if statement.isSymbol(after, Byte.equals), statement.isSymbol(after + 1, Byte.at), statement.isSymbol(after + 2, Byte.at) {
                savedSettings.insert(name)
            } else {
                restoredSettings.insert(name)
            }
        }
    }

    private func setsCharacterSet(_ statement: SQLStatement) -> Bool {
        statement.tokens.indices.contains { index in
            statement.word(index) == "CHARACTER_SET_CLIENT" && statement.isSymbol(index + 1, Byte.equals) && statement.word(index + 2) != nil
        }
    }

    // Each connection of the queue commits by itself. So a file with autocommit=0 changes nothing.
    private func noteAutocommit(_ statement: SQLStatement) throws {
        guard let index = statement.tokens.indices.first(where: { statement.word($0) == "AUTOCOMMIT" && statement.isSymbol($0 + 1, Byte.equals) }) else {
            return
        }

        let value = statement.identifier(index + 2)?.uppercased()

        if value == "0" || value == "OFF" {
            transaction.commitsByItself = false
        } else {
            transaction.commitsByItself = true
            transaction.hasRows = false
        }

        try applySetting(Array("SET SESSION autocommit=1".utf8), delimiter: [Byte.semicolon], asksMode: false)
    }

    private func applySetting(_ sql: [UInt8], delimiter: [UInt8], asksMode: Bool, kind: SQLObject.Kind = .setting) throws {
        let setting = ClientSession.Statement(sql, delimiter: delimiter)

        if plan.keepsObjectsForLater || plan.readsOnlyObjects {
            report.objects.append(SQLObject(kind: kind, sql: Data(sql), delimiter: String(decoding: delimiter, as: UTF8.self)))
        }

        guard let control else {
            noteModeFromText(sql)
            return
        }

        if asksMode {
            readMode(in: try control.run([setting, ClientSession.Statement(Self.modeQuestion)]))
            try checkCharacterSet()
        } else {
            try control.run([setting])
        }

        // The other connections need a setting of the session, and not a change of the database.
        if kind == .setting {
            queue?.add(setting: setting)
        }
    }

    private static let modeMark = "nexus-mode|"
    private static let modeQuestion = "SELECT CONCAT_WS('|','nexus-mode',@@sql_mode,@@character_set_client,@@foreign_key_checks)"

    private func askMode() throws {
        guard let control else {
            return
        }

        readMode(in: try control.run(Self.modeQuestion))
    }

    // The server decides what a SET means, also with a variable or a versioned comment.
    private func readMode(in lines: [String]) {
        guard let line = lines.last(where: { $0.hasPrefix(Self.modeMark) }) else {
            return
        }

        let values = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)

        guard values.count == 4 else {
            return
        }

        mode.readsBackslashAsText = values[1].contains("NO_BACKSLASH_ESCAPES")
        mode.readsDoubleQuotesAsName = values[1].contains("ANSI_QUOTES")
        mode.zeroGivesNumber = !values[1].contains("NO_AUTO_VALUE_ON_ZERO")
        mode.characterSet = values[2]
        // MySQL gives 0 and MariaDB gives OFF.
        mode.checksForeignKeys = values[3] != "0" && values[3] != "OFF"
    }

    private func checkCharacterSet() throws {
        guard Self.characterSets.contains(mode.characterSet) else {
            throw SQLLoadFailure.notUnderstood("The character set \(mode.characterSet).")
        }
    }

    // Without a server, for a file that mysqldump just made. It writes the sql_mode of each routine
    // as a text, and sets the old one back after it.
    private func noteModeFromText(_ sql: [UInt8]) {
        let text = String(decoding: sql, as: UTF8.self)

        guard text.range(of: "sql_mode", options: .caseInsensitive) != nil, text.range(of: "@@sql_mode", options: .caseInsensitive) == nil else {
            return
        }

        mode.readsBackslashAsText = text.contains("NO_BACKSLASH_ESCAPES")
    }

    // MARK: Views, triggers, routines and events

    private struct Object {
        let kind: SQLObject.Kind
        let name: String
        let drops: Bool
        let table: String?
    }

    private func object(in statement: SQLStatement) -> Object? {
        guard let first = statement.word(0), first == "CREATE" || first == "DROP" else {
            return nil
        }

        var index = 1

        // CREATE OR REPLACE ALGORITHM=MERGE DEFINER=`root`@`localhost` SQL SECURITY DEFINER VIEW
        while index < min(statement.tokens.count, 30) {
            if let word = statement.word(index), let kind = Self.objectWords[word] {
                return object(kind, statement, from: index + 1, drops: first == "DROP")
            }

            if statement.word(index) == "DEFINER", statement.isSymbol(index + 1, Byte.equals) {
                index += statement.isSymbol(index + 3, Byte.at) ? 5 : 3
                continue
            }

            guard let word = statement.word(index), ["OR", "REPLACE", "ALGORITHM", "UNDEFINED", "MERGE", "TEMPTABLE", "SQL", "SECURITY", "INVOKER", "DEFINER", "AGGREGATE"].contains(word) || statement.isSymbol(index - 1, Byte.equals) else {
                guard statement.isSymbol(index, Byte.equals) else {
                    return nil
                }

                index += 1
                continue
            }

            index += 1
        }

        return nil
    }

    private func object(_ kind: SQLObject.Kind, _ statement: SQLStatement, from start: Int, drops: Bool) -> Object {
        var index = start

        if kind == .package, statement.word(index) == "BODY" {
            index += 1
        }

        index = statement.skipping(["IF", "NOT", "EXISTS"], from: index)
        index = statement.skipping(["IF", "EXISTS"], from: index)

        // A name can have its database in front.
        if statement.isSymbol(index + 1, Byte.period) {
            index += 2
        }

        var table: String?

        if kind == .trigger, !drops, statement.word(index + 3) == "ON" {
            let first = index + 4
            table = statement.identifier(statement.isSymbol(first + 1, Byte.period) ? first + 2 : first)
        }

        return Object(kind: kind, name: statement.identifier(index) ?? "", drops: drops, table: table)
    }

    // A view reads no rows when the server makes it. So it does not wait for the rows, and a trigger
    // waits only for the rows of its own table.
    private func handleObject(_ object: Object, _ statement: SQLStatement) throws {
        let sql = converted(statement.bytes)

        guard !plan.keepsObjectsForLater, !plan.readsOnlyObjects else {
            report.objects.append(SQLObject(kind: object.kind, name: object.name, drops: object.drops, sql: Data(sql), delimiter: String(decoding: statement.delimiter, as: UTF8.self), table: object.table))
            return
        }

        switch object.kind {
        case .view:
            break
        case .trigger:
            if let name = object.table {
                let table = tables[name.lowercased()] ?? LoadTable(name: name)

                try finishIndexes(of: table)
                try queue?.wait(for: [table])
                table.hasTrigger = true
                tables[name.lowercased()] = table
            }
        default:
            try settle()
        }

        try run(sql, delimiter: statement.delimiter)
    }

    // MARK: Tables

    private func createTable(_ statement: SQLStatement) throws -> Bool {
        let nameIndex = statement.skipping(["IF", "NOT", "EXISTS"], from: 2)

        guard statement.hasNormalDelimiter, let name = statement.identifier(nameIndex), !statement.isSymbol(nameIndex + 1, Byte.period) else {
            return false
        }

        transaction.hasRows = false

        // CREATE TABLE ... SELECT reads other tables, so it waits for their rows.
        guard tables[name.lowercased()] == nil, statement.contains(anyOf: ["SELECT", "LIKE"]) == nil else {
            return false
        }

        if let large {
            try finishIndexes(of: large)
            self.large = nil
        }

        let table = LoadTable(name: name)
        var sql = converted(statement.bytes)

        if !mode.checksForeignKeys, CreateTable(sql) != nil, let rows = try largeRows(statement.bytes[statement.tokens[nameIndex].range]), let created = CreateTable(sql, keepsUnique: rows == .keepFirst) {
            sql = created.sql
            table.lateIndexes = created.indexStatements(table: name)
            table.hasLateUnique = created.hasLateUnique
            table.lateForeignKeys = created.foreignKeys
        }

        try createAndLearn(table, sql)

        tables[name.lowercased()] = table
        report.tables.append(name)
        hasForeignKeys = hasForeignKeys || statement.contains(anyOf: ["FOREIGN"]) != nil

        if !table.lateIndexes.isEmpty {
            large = table
            report.tablesWithLateIndexes += 1
        }

        return true
    }

    private enum LargeRows: String, CaseIterable {
        case keepFirst = "INSERT IGNORE INTO "
        case all = "INSERT INTO "
    }

    // Looks ahead in the file. The rows of a large table go on after this many bytes. nil for a small
    // table.
    private func largeRows(_ name: ArraySlice<UInt8>) throws -> LargeRows? {
        if input.count < plan.largeTable {
            try input.readMore(plan.largeTable - input.count)
        }

        guard input.count >= plan.largeTable else {
            return nil
        }

        return LargeRows.allCases.first { rows in
            input.contains(Array(rows.rawValue.utf8) + name, after: plan.largeTable / 2, before: plan.largeTable + (2 << 20))
        }
    }

    private static let tableMark = "nexus-table|"
    private static let columnMark = "nexus-column|"

    private func createAndLearn(_ table: LoadTable, _ sql: [UInt8]?) throws {
        guard let control else {
            return
        }

        let name = SQLName.string(table.name)
        let facts = """
            SELECT CONCAT_WS('|','nexus-table',ENGINE,(SELECT COUNT(*) FROM information_schema.STATISTICS s WHERE s.TABLE_SCHEMA=DATABASE() AND s.TABLE_NAME=t.TABLE_NAME AND s.INDEX_NAME='PRIMARY')) \
            FROM information_schema.TABLES t WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME=\(name) AND TABLE_TYPE<>'VIEW'
            """
        let columns = """
            SELECT CONCAT_WS('|','nexus-column',EXTRA,DATA_TYPE,COLUMN_NAME) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME=\(name) ORDER BY ORDINAL_POSITION
            """
        let statements = (sql.map { [ClientSession.Statement($0)] } ?? []) + [facts, columns].map { ClientSession.Statement($0) }

        learn(table, from: try control.run(statements))
    }

    private func learn(_ table: LoadTable, from lines: [String]) {
        guard let facts = lines.first(where: { $0.hasPrefix(Self.tableMark) })?.split(separator: "|", omittingEmptySubsequences: false), facts.count == 3 else {
            table.isKnown = false
            return
        }

        table.isKnown = true
        table.needsOrder = facts[1].lowercased() != "innodb" || facts[2] == "0"
        table.columns = []
        table.counter = nil
        table.hasBinaryColumn = false

        for line in lines where line.hasPrefix(Self.columnMark) {
            let values = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)

            guard values.count == 4 else {
                continue
            }

            let name = values[3].lowercased()

            if values[1].lowercased().contains("auto_increment") {
                table.counter = name
            }

            if !values[1].uppercased().contains("INVISIBLE") {
                table.columns.append(name)
            }

            if ["binary", "blob"].contains(where: values[2].lowercased().hasSuffix) {
                table.hasBinaryColumn = true
            }
        }
    }

    private func droppedTable(_ statement: SQLStatement) -> String? {
        guard statement.word(1) == "TABLE" else {
            return nil
        }

        let index = statement.skipping(["IF", "EXISTS"], from: 2)
        return statement.tokens.count == index + 1 ? statement.identifier(index) : nil
    }

    // Everything that the loader does not know better runs alone, after all that came before it.
    private func runAlone(_ statement: SQLStatement, first: String) throws {
        try settle()
        report.waits += 1

        let bytes = ["INSERT", "REPLACE"].contains(first) ? statement.bytes : converted(statement.bytes)

        if ["INSERT", "REPLACE"].contains(first) {
            try checkText(bytes)
        }

        queue?.note(try run(bytes, delimiter: statement.delimiter), of: others.name)
        transaction.hasRows = ["INSERT", "REPLACE", "UPDATE", "DELETE"].contains(first)

        guard ["CREATE", "ALTER", "DROP", "RENAME"].contains(first) else {
            return
        }

        if first == "ALTER" || first == "CREATE" {
            hasForeignKeys = hasForeignKeys || statement.contains(anyOf: ["FOREIGN"]) != nil
        }

        if first == "CREATE", statement.word(1) == "TABLE", let name = statement.identifier(statement.skipping(["IF", "NOT", "EXISTS"], from: 2)), tables[name.lowercased()] == nil {
            tables[name.lowercased()] = LoadTable(name: name)
            report.tables.append(name)
        }

        try learnAgain(after: statement)
    }

    // phpMyAdmin adds each key after the rows with an ALTER TABLE of its own. Only the tables that the
    // statement names can be different now.
    private func learnAgain(after statement: SQLStatement) throws {
        let names = Set(statement.tokens.indices.compactMap { statement.identifier($0)?.lowercased() })

        for (name, table) in tables where names.contains(name) {
            try createAndLearn(table, nil)
        }
    }

    // MARK: Order

    private func finishIndexes(of table: LoadTable) throws {
        guard !table.lateIndexes.isEmpty, let queue else {
            return
        }

        try queue.wait(for: [table])

        let statements = table.lateIndexes.map { ClientSession.Statement($0) }
        table.lateIndexes = []
        table.hasLateUnique = false
        try queue.send(statements, to: table, inOrder: true)
    }

    // All that the file asked for until here is done after this.
    private func settle() throws {
        guard let queue else {
            return
        }

        for table in tables.values {
            try finishIndexes(of: table)
        }

        large = nil
        try queue.wait(for: tables.values)

        let waiting = tables.values.sorted { $0.name < $1.name }.filter { !$0.lateForeignKeys.isEmpty }

        guard !waiting.isEmpty else {
            return
        }

        // The file made these tables without the checks, and a site can have a row that breaks a key. A
        // dump turns the checks on again in its last lines, and settle often runs after them.
        if mode.checksForeignKeys {
            try run(Array("SET SESSION foreign_key_checks = 0".utf8))
        }

        for table in waiting {
            let keys = table.lateForeignKeys.map { "ADD \($0)" }.joined(separator: ", ")
            table.lateForeignKeys = []
            try run(Array("ALTER TABLE \(SQLName.quoted(table.name)) \(keys)".utf8))
        }

        if mode.checksForeignKeys {
            try run(Array("SET SESSION foreign_key_checks = 1".utf8))
        }
    }

    @discardableResult
    private func run(_ sql: [UInt8], delimiter: [UInt8] = [Byte.semicolon]) throws -> [String] {
        try control?.run([ClientSession.Statement(sql, delimiter: delimiter)]) ?? []
    }

    // MySQL does not know some definitions of MariaDB.
    private func converted(_ sql: [UInt8]) -> [UInt8] {
        plan.convertsFromMariaDB ? MariaDBDefinitions.forMySQL(sql) : sql
    }
}
