import Foundation
import Testing
@testable import NexusSQL

struct SQLScannerTests {
    private func end(of text: String, delimiter: String = ";", readsBackslashAsText: Bool = false, isWholeRest: Bool = false) -> Int? {
        Array(text.utf8).withUnsafeBufferPointer { bytes in
            SQLScanner(bytes: bytes, delimiter: Array(delimiter.utf8), readsBackslashAsText: readsBackslashAsText, isWholeRest: isWholeRest).endOfStatement(from: 0)
        }
    }

    private func scan(_ text: String, counter: PlainInsert.Counter = .none, zeroGivesNumber: Bool = false, readsDoubleQuotesAsName: Bool = false) -> PlainInsert.Scan {
        Array(text.utf8).withUnsafeBufferPointer { bytes in
            PlainInsert.scan(SQLScanner(bytes: bytes), from: 0, zeroGivesNumber: zeroGivesNumber, readsDoubleQuotesAsName: readsDoubleQuotesAsName) { _, _ in counter }
        }
    }

    @Test(arguments: [
        "INSERT INTO t VALUES ('a;b')",
        "INSERT INTO t VALUES ('it''s; one')",
        #"INSERT INTO t VALUES ('it\'s; one')"#,
        #"INSERT INTO t VALUES ("a;b", 'c\\')"#,
        "CREATE TABLE `a;b` (id INT)",
        "SELECT 1 -- a ; b\n",
        "SELECT 1 # a ; 'b\n",
        "SELECT 1 /* a ; 'b */",
        "SELECT 5--1",
        "SELECT 6/2",
        "/*!40101 SET NAMES utf8mb4 */",
    ])
    func aStatementEndsAtItsOwnSemicolon(_ statement: String) {
        #expect(end(of: "\(statement); SELECT 2;") == statement.utf8.count)
    }

    @Test func aBackslashIsATextInTheModeWithoutEscapes() {
        let text = #"INSERT INTO t VALUES ('c:\temp\'); SELECT 1;"#

        #expect(end(of: text, readsBackslashAsText: true) == 33)
        #expect(end(of: text) == nil)
    }

    @Test func aLongDelimiterEndsAProcedure() {
        let body = "CREATE PROCEDURE p() BEGIN SELECT ';'; SELECT 1; END "

        #expect(end(of: "\(body);;\n", delimiter: ";;") == body.utf8.count)
        #expect(end(of: "\(body)$$\n", delimiter: "$$") == body.utf8.count)
    }

    @Test(arguments: ["SELECT 'a", "SELECT `a", "SELECT 1 /* a", "SELECT 1"])
    func aStatementThatGoesOnNeedsMoreBytes(_ text: String) {
        #expect(end(of: text) == nil)
    }

    @Test func theWordsOfAStatementLeaveOutTheMarksOfAVersion() {
        let statement = SQLStatement(Array("/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `a``b` BEFORE INSERT ON `t` FOR EACH ROW SET @x = 'y' */".utf8))

        #expect(statement.word(0) == "CREATE")
        #expect(statement.word(1) == "DEFINER")
        #expect(statement.isSymbol(2, UInt8(ascii: "=")))
        #expect(statement.identifier(3) == "root")
        #expect(statement.word(6) == "TRIGGER")
        #expect(statement.identifier(7) == "a`b")
        #expect(statement.tokens.last?.kind == .string)
    }

    @Test(arguments: [
        "INSERT INTO `t` VALUES (1,'a',NULL,-1.5,1e-5,0x4D,_binary 'x',X'00',TRUE);",
        "insert into t (`a`, b) values\n(1, 'x'),\n(2, 'y');",
        "INSERT INTO `a``b` VALUES (_binary 0x4D5A,'');",
        "INSERT INTO t VALUE (.5);",
    ])
    func anInsertWithPlainValuesIsPlain(_ text: String) {
        guard case .plain(let insert) = scan(text + " SELECT 1;") else {
            Issue.record("not plain: \(text)")
            return
        }

        #expect(insert.end == text.utf8.count)
        #expect(!insert.letsServerNumber)
    }

    @Test(arguments: [
        "INSERT INTO t VALUES (NOW());",
        "INSERT INTO t VALUES (1+2);",
        "INSERT INTO t VALUES (12abc);",
        "INSERT INTO t VALUES ('a' 'b');",
        "INSERT INTO t VALUES ((1));",
        "INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a=1;",
        "INSERT INTO t SELECT * FROM u;",
        "INSERT INTO db.t VALUES (1);",
        "INSERT INTO t VALUES (DEFAULT);",
        "INSERT INTO t VALUES (@a);",
        "INSERT INTO t SET a = 1;",
        "INSERT INTO t VALUES ();",
    ])
    func anotherInsertIsNotPlain(_ text: String) {
        #expect(scan(text) == .other)
    }

    @Test func theInsertOfDuplicatorIsPlainAndKeepsItsOrder() {
        let text = #"INSERT IGNORE INTO `wp_options` VALUES \#n("1", "note", "caf\"é""x;"),("2","","");"#

        guard case .plain(let insert) = scan(text) else {
            Issue.record("not plain")
            return
        }

        #expect(insert == PlainInsert(table: "wp_options", end: text.utf8.count, letsServerNumber: false, keepsFirstRow: true))
        #expect(scan(text, readsDoubleQuotesAsName: true) == .other)
        #expect(scan(#"INSERT INTO t VALUES ("0","x");"#, counter: .column(0), zeroGivesNumber: true) == .plain(PlainInsert(table: "t", end: 31, letsServerNumber: true, keepsFirstRow: false)))
    }

    @Test(arguments: ["INSERT INTO `t` VALUES (1,'a", "INSERT INTO `t` VALUES (1),(2)", "INSERT INTO `t` VALUES (12", "INS"])
    func anInsertThatGoesOnNeedsMoreBytes(_ text: String) {
        #expect(scan(text) == .needsMore)
    }

    @Test(arguments: [
        ("INSERT INTO t VALUES ('x',NULL);", false, true),
        ("INSERT INTO t VALUES ('x',5),('y',null);", false, true),
        ("INSERT INTO t VALUES ('x',0);", true, true),
        ("INSERT INTO t VALUES ('x','0');", true, true),
        ("INSERT INTO t VALUES ('x',0);", false, false),
        ("INSERT INTO t VALUES ('a,NULL',5);", true, false),
        ("INSERT INTO t VALUES (NULL,10);", true, false),
    ])
    func aRowWithoutItsNumberIsFound(_ text: String, zeroGivesNumber: Bool, expected: Bool) {
        guard case .plain(let insert) = scan(text, counter: .column(1), zeroGivesNumber: zeroGivesNumber) else {
            Issue.record("not plain: \(text)")
            return
        }

        #expect(insert.letsServerNumber == expected)
    }

    @Test func theNoticeOfALoadNamesTheFirstChangedColumns() {
        let changes = (1...7).map { SQLLoadReport.ChangedRows(table: "t\($0)", message: "Data truncated for column 'name' at row 3", count: 2) }
        let withoutTable = [SQLLoadReport.ChangedRows(table: "", message: "Out of range value for column 'n' at row 1", count: 1)]

        #expect(SQLLoadReport.notice(of: [], server: "MySQL") == nil)
        #expect(SQLLoadReport.notice(of: Array(changes.prefix(1)), server: "MySQL") == "MySQL could not keep each value as it is. t1: Data truncated for column 'name'.")
        #expect(SQLLoadReport.notice(of: withoutTable, server: "MariaDB") == "MariaDB could not keep each value as it is. Out of range value for column 'n'.")
        #expect(SQLLoadReport.notice(of: changes, server: "MySQL")?.hasSuffix("t5: Data truncated for column 'name'. MySQL gave 2 more of these messages.") == true)
    }

    @Test func theIndexesAndForeignKeysOfATableGoOut() throws {
        let created = try #require(CreateTable(Array("""
            CREATE TABLE `orders` (
              `id` bigint unsigned NOT NULL AUTO_INCREMENT,
              `note` text COMMENT 'a, KEY `x` AUTO_INCREMENT',
              PRIMARY KEY (`id`),
              UNIQUE KEY `note` (`note`(20)),
              FULLTEXT KEY `words` (`note`),
              CONSTRAINT `a``b` FOREIGN KEY (`id`) REFERENCES `t` (`id`),
              CONSTRAINT `positive` CHECK ((`id` > 0)),
              KEY `last` (`id`,`note`(5))
            ) ENGINE=InnoDB AUTO_INCREMENT=5
            """.utf8)))

        #expect(String(decoding: created.sql, as: UTF8.self) == """
            CREATE TABLE `orders` (
              `id` bigint unsigned NOT NULL AUTO_INCREMENT,
              `note` text COMMENT 'a, KEY `x` AUTO_INCREMENT',
              PRIMARY KEY (`id`),
              CONSTRAINT `positive` CHECK ((`id` > 0))
            ) ENGINE=InnoDB AUTO_INCREMENT=5
            """)
        #expect(created.foreignKeys == ["CONSTRAINT `a``b` FOREIGN KEY (`id`) REFERENCES `t` (`id`)"])
        #expect(created.indexStatements(table: "orders").map { String(decoding: $0, as: UTF8.self) } == [
            "ALTER TABLE `orders` ADD UNIQUE KEY `note` (`note`(20)), ADD KEY `last` (`id`,`note`(5))",
            "ALTER TABLE `orders` ADD FULLTEXT KEY `words` (`note`)",
        ])
    }

    @Test func aUniqueIndexStaysForRowsWithInsertIgnore() throws {
        let sql = Array("CREATE TABLE `t` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`),\n  UNIQUE KEY `a` (`id`),\n  KEY `b` (`id`)\n) ENGINE=InnoDB".utf8)
        let kept = try #require(CreateTable(sql, keepsUnique: true))
        let late = try #require(CreateTable(sql))

        #expect(String(decoding: kept.sql, as: UTF8.self) == "CREATE TABLE `t` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`),\n  UNIQUE KEY `a` (`id`)\n) ENGINE=InnoDB")
        #expect(kept.indexes == ["KEY `b` (`id`)"])
        #expect(!kept.hasLateUnique)
        #expect(late.hasLateUnique)
    }

    @Test(arguments: [
        "CREATE TABLE `t` (\n  `id` int NOT NULL,\n  KEY `id` (`id`)\n) ENGINE=InnoDB",
        "CREATE TABLE `t` (\n  `a` int NOT NULL,\n  `id` int NOT NULL AUTO_INCREMENT,\n  PRIMARY KEY (`a`),\n  KEY `id` (`id`)\n) ENGINE=InnoDB",
        "CREATE TABLE t (id INT PRIMARY KEY, a INT, KEY a (a))",
        "CREATE TABLE `t` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB WITH SYSTEM VERSIONING",
    ])
    func anotherTableKeepsItsIndexes(_ sql: String) {
        #expect(CreateTable(Array(sql.utf8)) == nil)
    }

    @Test func theDefinitionsOfMariaDBChangeForMySQL() {
        let changed = MariaDBDefinitions.forMySQL(Array("""
            CREATE TABLE `t` (
              `id` uuid NOT NULL DEFAULT uuid(),
              `ip` inet6 DEFAULT NULL,
              `data` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT NULL CHECK (json_valid(`data`)),
              `at` datetime DEFAULT current_timestamp(),
              `note` text DEFAULT 'x' COMMENT 'ENGINE',
              CONSTRAINT `CONSTRAINT_1` CHECK (`ip` <> '')
            ) ENGINE=Aria DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_uca1400_ai_ci PAGE_CHECKSUM=1
            """.utf8))

        #expect(String(decoding: changed, as: UTF8.self) == """
            CREATE TABLE `t` (
              `id` char(36) NOT NULL DEFAULT (uuid()),
              `ip` varchar(45) DEFAULT NULL,
              `data` json DEFAULT NULL,
              `at` datetime DEFAULT current_timestamp(),
              `note` text DEFAULT ('x') COMMENT 'ENGINE',
              CHECK (`ip` <> '')
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """)
    }
}
