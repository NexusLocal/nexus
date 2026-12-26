import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor
import Testing
@testable import NexusEngine

// The loader and the packer in the import, the copy, the trash and the dump file of a workspace, with a
// real server. NEXUS_REAL_RUNTIMES names the runtimes folder of a Nexus install.
extension NexusEngineTests {
    private static let mysqlHead = "-- MySQL dump 10.13  Distrib 8.4.0, for macos (arm64)\n"
    private static let postgresHead = "--\n-- PostgreSQL database dump\n--\n\n"

    func write(_ sql: String, as name: String, on server: RealServer) throws -> URL {
        let folder = server.paths.run.appending(path: "test", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name, directoryHint: .notDirectory)
        try Data(sql.utf8).write(to: file)
        return file
    }

    func load(_ sql: String, into name: String, existing: DumpExisting? = nil, on server: RealServer) async throws -> NexusResponse {
        let file = try write(sql, as: "\(name).sql", on: server)
        return await server.engine.handle(.importDump(DumpImport(file: file.path(percentEncoded: false), target: .instance(server.id), name: name, existing: existing)))
    }

    private func packetLimit(of server: RealServer) async throws -> String {
        try await server.client.query("SELECT @@global.max_allowed_packet")
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aRealImportSaysWhichValuesTheServerChanged(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let kind = runtime.hasPrefix("mysql") ? "MySQL" : "MariaDB"
            let limit = try await packetLimit(of: server)
            let sql = "CREATE TABLE names (id INT PRIMARY KEY, name VARCHAR(5));\nINSERT INTO names VALUES (1,'short'),(2,'much too long');\n"

            async let first = load(sql, into: "first", on: server)
            async let second = load(sql, into: "second", on: server)
            let answers = try await [first, second]
            let source = DatabaseServer(host: "127.0.0.1", port: server.client.endpoint.port, account: .newInstance)
            let copied = await server.engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "first", instance: server.id, name: "third")))

            #expect(answers == ["first", "second"].map { name in
                .doneWithNotice(message: "\(name).sql is loaded into the new database \(name) on \(server.id). \(kind) could not keep each value as it is. names: Data truncated for column 'name'.")
            })
            #expect(try await server.client.query("SELECT GROUP_CONCAT(QUOTE(name) ORDER BY id) FROM names", database: "second") == "'short','much '")
            if case .done = copied {} else { Issue.record("the copy failed: \(copied)") }
            #expect(try await packetLimit(of: server) == limit)
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17"])
    func aRealImportRefusesAFileThatIsNotComplete(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let head = server.isMySQL ? Self.mysqlHead : Self.postgresHead
            let end = server.isMySQL ? "Dump completed" : "PostgreSQL database dump complete"
            let sql = "\(head)CREATE TABLE notes (id INT PRIMARY KEY);\nINSERT INTO notes VALUES (1);\n"

            let cut = try await load(sql, into: "cut", on: server)
            let whole = try await load("\(sql)-- \(end)\n", into: "whole", on: server)

            guard case .failure(let message) = cut else {
                Issue.record("the file that is cut off loaded: \(cut)")
                return
            }
            #expect(message.contains("The last line of the dump, \"\(end)\", is not there."))
            #expect(try await !server.client.exists("cut"))
            if case .done = whole {} else { Issue.record("the whole file did not load: \(whole)") }
            #expect(try await server.client.query("SELECT COUNT(*) FROM notes", database: "whole") == "1")
        }
    }

    // The loader makes the indexes of a large table after its rows. But INSERT IGNORE needs a unique index to
    // see which row is a second one. In the second file, those rows start after 8 MB.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"], [0, 1600])
    func aLargeTableSkipsTheSecondRowsOfInsertIgnore(_ runtime: String, _ firstIgnore: Int) async throws {
        try await withRealServer(runtime) { server in
            let text = String(repeating: "x", count: 5000)
            let rows = (1...2400).map { id in
                let isSecond = id > firstIgnore && id % 100 == 0
                return "INSERT \(id > firstIgnore ? "IGNORE " : "")INTO `people` VALUES (\(id),'\(isSecond ? id - 1 : id)@example.com','\(id) \(text)');\n"
            }.joined()
            let sql = "SET FOREIGN_KEY_CHECKS=0;\nCREATE TABLE `people` (\n  `id` int NOT NULL,\n  `email` varchar(100) NOT NULL,\n  `body` text,\n  PRIMARY KEY (`id`),\n  UNIQUE KEY `email` (`email`),\n  KEY `body` (`body`(20))\n) ENGINE=InnoDB;\n\(rows)"

            let answer = try await load(sql, into: "people", on: server)

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            let skipped = (2400 - firstIgnore) / 100
            #expect(try await server.client.query("SELECT COUNT(*), COUNT(DISTINCT email), SUM(id > \(firstIgnore) AND id % 100 = 0) FROM people", database: "people") == "\(2400 - skipped)\t\(2400 - skipped)\t0")
            #expect(try await server.client.query("SELECT GROUP_CONCAT(DISTINCT INDEX_NAME ORDER BY INDEX_NAME) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = 'people'") == "body,email,PRIMARY")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aRealImportLeavesTheOtherDatabasesAlone(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let two = try await load("USE `a`;\nCREATE TABLE x (id INT);\nUSE `b`;\nCREATE TABLE x (id INT);\n", into: "two", on: server)
            let byName = try await load("CREATE TABLE x (id INT);\nINSERT INTO shop.orders (title) VALUES ('of the file');\n", into: "byname", on: server)

            try await server.client.query("CREATE DATABASE other; CREATE TABLE other.lines (id INT PRIMARY KEY, order_id INT, FOREIGN KEY (order_id) REFERENCES shop.orders (id))")
            let replaced = try await load("CREATE TABLE orders (id INT);\n", into: "shop", existing: .replaceDatabase, on: server)

            for answer in [two, byName, replaced] {
                if case .failure = answer {} else { Issue.record("the import did not stop: \(answer)") }
            }
            #expect(try await !server.client.exists("two"))
            #expect(try await !server.client.exists("byname"))
            #expect(try await server.titles() == "first,caf\u{e9} \u{1F600}")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aFileThatTheLoaderDoesNotKnowLoadsOnceThroughTheClient(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let sql = """
                CREATE TABLE notes (id INT AUTO_INCREMENT PRIMARY KEY, note VARCHAR(50));
                INSERT INTO notes (note) VALUES ('one'),('two');
                PREPARE more FROM 'INSERT INTO notes (note) VALUES (?)';
                SET @note = 'three';
                EXECUTE more USING @note;

                """

            let answer = try await load(sql, into: "notes", on: server)

            #expect(answer == .done(message: "notes.sql is loaded into the new database notes on \(server.id)."))
            #expect(try await server.client.query("SELECT GROUP_CONCAT(note ORDER BY id) FROM notes", database: "notes") == "one,two,three")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17"])
    func aRealDumpInTheTrashLoadsAgain(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            if server.isMySQL {
                try await server.client.query("ALTER DATABASE shop COLLATE utf8mb4_bin; CREATE TABLE gone (id INT); CREATE VIEW broken AS SELECT id FROM gone; DROP TABLE gone", database: "shop")
            }

            let work = server.paths.run.appending(path: "trash-test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let endpoint = server.client.endpoint
            let copier = DatabaseCopier(tools: server.client.tools, source: endpoint, target: endpoint, work: work, command: try await server.engine.dumpFilterCommand())
            try copier.prepare()

            let dump = try await server.engine.writeDump(of: "shop", as: "shop", with: copier, instance: server.id, kind: server.client.tools.kind)
            let restored = await server.engine.handle(.restoreDump(file: dump.lastPathComponent, instance: server.id, name: "again"))

            #expect(restored == .done(message: "\(dump.lastPathComponent) is restored into \(server.id) as again."))
            #expect(try await server.query("SELECT title FROM titles ORDER BY title DESC", database: "again") == "first\ncaf\u{e9} \u{1F600}")

            if server.isMySQL {
                let text = try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: ["-dc", dump.path(percentEncoded: false)])).standardOutput
                #expect(text.hasPrefix("-- Nexus left out the view broken, because it did not work.\nALTER DATABASE CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;\n"))
                #expect(try await server.client.query("SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'again'") == "utf8mb4_bin")
            }
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aRowAboveTheLimitOfTheServerLoadsWhenOnlyTheTablesChange(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let limit = try #require(Int(try await packetLimit(of: server)))
            let value = String(repeating: "61", count: limit / 2 + 1)
            let sql = "DROP TABLE IF EXISTS files;\nCREATE TABLE files (id INT PRIMARY KEY, content LONGBLOB);\nINSERT INTO files VALUES (1,0x\(value));\n"

            let answer = try await load(sql, into: "shop", existing: .replaceTables, on: server)

            if case .done = answer {} else { Issue.record("the large row did not load: \(answer)") }
            #expect(try await server.client.query("SELECT LENGTH(content) FROM files", database: "shop") == "\(limit / 2 + 1)")
            #expect(try await server.titles() == "first,caf\u{e9} \u{1F600}")
            #expect(try await packetLimit(of: server) == "\(limit)")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aRealCopyLeavesOutAViewThatDoesNotWork(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query("CREATE TABLE gone (id INT); CREATE VIEW broken AS SELECT id FROM gone; CREATE VIEW works AS SELECT id FROM orders; DROP TABLE gone", database: "shop")
            let source = DatabaseServer(host: "127.0.0.1", port: server.client.endpoint.port, account: .newInstance)

            let copied = await server.engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "shop", instance: server.id, name: "copied")))

            guard case .doneWithNotice(let message) = copied else {
                Issue.record("the copy has no notice: \(copied)")
                return
            }
            #expect(message.hasSuffix("The view broken is not in the copy, because it does not work in shop either. All tables are there."))
            #expect(try await server.query("SELECT title FROM titles ORDER BY title DESC", database: "copied") == "first\ncaf\u{e9} \u{1F600}")
            #expect(try await server.client.query("SELECT GROUP_CONCAT(TABLE_NAME ORDER BY TABLE_NAME) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = 'copied' AND TABLE_NAME IN ('broken', 'works')") == "works")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aDatabaseThatAnotherOnePointsToGetsEmpty(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query("CREATE DATABASE other; CREATE TABLE other.lines (id INT PRIMARY KEY, order_id INT, FOREIGN KEY (order_id) REFERENCES shop.orders (id))")

            try await server.engine.emptyDatabases(["shop"], client: server.client)

            #expect(try await server.client.query("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'shop'") == "0")
            #expect(try await server.client.query("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'other'") == "1")
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func theLinksOfADumpChangeOnTheWayToTheLoader(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let options = "CREATE TABLE `wp_options` (\n  `option_id` bigint NOT NULL,\n  `option_name` varchar(191),\n  `option_value` longtext,\n  PRIMARY KEY (`option_id`)\n);\n"
            let file = try write("\(options)INSERT INTO `wp_options` VALUES (1,'home','https://shop.com'),(2,'text','see https://shop.com/about');\n", as: "live.sql", on: server)
            let plan = SQLDumpFilter.Plan(prefix: "wp_", rules: [LiveURLRule(from: "https://shop.com", to: "https://ws.test")])
            try await server.client.query("CREATE DATABASE workspace CHARACTER SET utf8mb4")

            let report = try await server.engine.loadWorkspaceDump(file, into: "workspace", tools: server.client.tools, client: server.client, owner: "test", links: plan)

            #expect(report?.changedValues == 2)
            #expect(try await server.client.query("SELECT GROUP_CONCAT(option_value ORDER BY option_id) FROM wp_options", database: "workspace") == "https://ws.test,see https://ws.test/about")
        }
    }
}
