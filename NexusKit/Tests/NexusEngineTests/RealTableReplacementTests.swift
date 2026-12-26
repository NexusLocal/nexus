import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor
import Testing
@testable import NexusEngine

// "Replace only the tables" with a real MySQL and MariaDB: all tables of the file get in place at once, or
// nothing changes. NEXUS_REAL_RUNTIMES names the runtimes folder of a Nexus install.
extension NexusEngineTests {
    private static let servers = ["mysql/8.4", "mariadb/11.4"]

    // The file replaces customers and invoices. The other tables stay.
    private static let family = """
        CREATE TABLE customers (id INT PRIMARY KEY, region INT NOT NULL, UNIQUE KEY place (region, id)) ENGINE=InnoDB;
        CREATE TABLE products (id INT PRIMARY KEY) ENGINE=InnoDB;
        CREATE TABLE invoices (id INT PRIMARY KEY, first_id INT, customer_id INT, product_id INT, KEY (first_id), KEY (customer_id), KEY (product_id),
          CONSTRAINT invoice_first FOREIGN KEY (first_id) REFERENCES invoices (id),
          CONSTRAINT invoice_customer FOREIGN KEY (customer_id) REFERENCES customers (id),
          CONSTRAINT invoice_product FOREIGN KEY (product_id) REFERENCES products (id) ON DELETE SET NULL) ENGINE=InnoDB;
        CREATE TABLE notes (id INT AUTO_INCREMENT PRIMARY KEY, customer_id INT, KEY (customer_id),
          CONSTRAINT note_customer FOREIGN KEY (customer_id) REFERENCES customers (id) ON DELETE CASCADE ON UPDATE CASCADE) ENGINE=InnoDB;
        CREATE TABLE visits (id INT AUTO_INCREMENT PRIMARY KEY, region INT, customer_id INT, KEY (region, customer_id),
          CONSTRAINT visit_customer FOREIGN KEY (region, customer_id) REFERENCES customers (region, id) ON DELETE SET NULL) ENGINE=InnoDB;
        INSERT INTO customers VALUES (1, 10), (2, 10);
        INSERT INTO products VALUES (7);
        INSERT INTO invoices VALUES (1, NULL, 1, 7), (2, 1, 2, 7);
        INSERT INTO notes (customer_id) VALUES (1), (2);
        INSERT INTO visits (region, customer_id) VALUES (10, 1);
        """

    private static let newFamily = """
        DROP TABLE IF EXISTS `customers`;
        CREATE TABLE `customers` (id INT PRIMARY KEY, region INT NOT NULL, UNIQUE KEY place (region, id)) ENGINE=InnoDB;
        INSERT INTO `customers` VALUES (1,10),(2,10),(3,30);
        DROP TABLE IF EXISTS `invoices`;
        CREATE TABLE `invoices` (id INT PRIMARY KEY, first_id INT, customer_id INT, product_id INT, KEY (first_id), KEY (customer_id), KEY (product_id),
          CONSTRAINT invoice_first FOREIGN KEY (first_id) REFERENCES invoices (id),
          CONSTRAINT invoice_customer FOREIGN KEY (customer_id) REFERENCES customers (id),
          CONSTRAINT invoice_product FOREIGN KEY (product_id) REFERENCES products (id) ON DELETE SET NULL) ENGINE=InnoDB;
        INSERT INTO `invoices` VALUES (5,NULL,3,7),(6,5,3,7);

        """

    // Everything that a dump has: the tables with their rows and keys, the views, triggers, routines and
    // events.
    private func contents(of server: RealServer) async throws -> String {
        let point = MySQLPoint(tools: server.client.tools, client: server.client, command: URL(filePath: "/usr/bin/true"), work: server.paths.run)
        return try await CommandRunner.run(point.dumpCommand("shop", more: ["--skip-dump-date"])).standardOutput
    }

    private func databases(of server: RealServer) async throws -> Set<String> {
        Set(try await server.client.query("SHOW DATABASES").split(separator: "\n").map(String.init)).subtracting(["information_schema", "mysql", "performance_schema", "sys"])
    }

    private func foreignKeys(of server: RealServer) async throws -> Set<String> {
        let rows = try await server.client.query("""
            SELECT k.TABLE_SCHEMA, k.TABLE_NAME, k.CONSTRAINT_NAME, k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME, k.REFERENCED_COLUMN_NAME, r.UPDATE_RULE, r.DELETE_RULE \
            FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r \
            ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME AND r.TABLE_NAME = k.TABLE_NAME \
            WHERE k.REFERENCED_TABLE_NAME IS NOT NULL ORDER BY 1, 2, 3, k.ORDINAL_POSITION
            """)
        return Set(rows.split(separator: "\n").map(String.init))
    }

    private func accepts(_ sql: String, on server: RealServer) async -> Bool {
        (try? await server.client.query(sql, database: "shop")) != nil
    }

    private func journals(of server: RealServer) -> [String] {
        let folder = server.paths.restorePoints.appending(path: ".journals").path(percentEncoded: false)
        return (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.0", "mysql/8.4", "mariadb/11.4"])
    func theForeignKeysPointToTheTablesOfTheFile(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query(Self.family, database: "shop")
            try await server.client.query("CREATE DATABASE other; CREATE TABLE other.lines (customer_id INT, KEY (customer_id), CONSTRAINT line_customer FOREIGN KEY (customer_id) REFERENCES shop.customers (id)) ENGINE=InnoDB; CREATE TABLE other.rules (first INT, second INT, KEY (first), KEY (second), CONSTRAINT no_action FOREIGN KEY (first) REFERENCES shop.customers (id) ON UPDATE NO ACTION ON DELETE NO ACTION, CONSTRAINT restricted FOREIGN KEY (second) REFERENCES shop.customers (id) ON UPDATE RESTRICT ON DELETE RESTRICT) ENGINE=InnoDB; INSERT INTO other.lines VALUES (1)")
            let keys = try await foreignKeys(of: server)

            let answer = try await load(Self.newFamily, into: "shop", existing: .replaceTables, on: server)

            #expect(answer == .done(message: "shop.sql is loaded into shop on \(server.id). The tables of the dump replaced their old tables. The other tables stay as they were. Nexus saved a restore point of the old shop first."))
            let keysAfterTheImport = try await foreignKeys(of: server)
            #expect(keysAfterTheImport.symmetricDifference(keys) == [])
            #expect(try await databases(of: server) == ["shop", "other"])
            #expect(try await server.client.query("SELECT GROUP_CONCAT(id ORDER BY id) FROM invoices", database: "shop") == "5,6")
            #expect(try await server.titles() == "first,caf\u{e9} \u{1F600}")

            for (table, right, wrong) in [
                ("notes (customer_id)", "3", "99"),
                ("visits (region, customer_id)", "30, 3", "10, 3"),
                ("other.lines (customer_id)", "3", "99"),
                ("invoices", "8, 5, 1, 7", "9, 5, 1, 99"),
                ("invoices", "10, 8, 3, 7", "11, 99, 3, 7"),
            ] {
                let takesRight = await accepts("INSERT INTO \(table) VALUES (\(right))", on: server)
                let takesWrong = await accepts("INSERT INTO \(table) VALUES (\(wrong))", on: server)
                #expect(takesRight, "\(table) refused \(right)")
                #expect(!takesWrong, "\(table) took \(wrong)")
            }

            try await server.client.query("UPDATE customers SET id = 20 WHERE id = 2; DELETE FROM products", database: "shop")
            #expect(try await server.client.query("SELECT GROUP_CONCAT(customer_id ORDER BY customer_id) FROM notes", database: "shop") == "1,3,20")
            #expect(try await server.client.query("SELECT COUNT(*) FROM invoices WHERE product_id IS NOT NULL", database: "shop") == "0")
            #expect(journals(of: server) == [])
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers)
    func aForeignKeyToATableThatIsNotThereArrivesToo(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let sql = "CREATE TABLE `lines` (id INT PRIMARY KEY, gone_id INT, KEY (gone_id), CONSTRAINT line_gone FOREIGN KEY (gone_id) REFERENCES gone (id)) ENGINE=InnoDB;\n"

            let answer = try await load(sql, into: "shop", existing: .replaceTables, on: server)

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            try await server.client.query("SET foreign_key_checks = 0; CREATE TABLE gone (id INT PRIMARY KEY) ENGINE=InnoDB; INSERT INTO gone VALUES (1)", database: "shop")
            let takesRight = await accepts("INSERT INTO `lines` VALUES (1, 1)", on: server)
            let takesWrong = await accepts("INSERT INTO `lines` VALUES (2, 2)", on: server)
            #expect(takesRight)
            #expect(!takesWrong)
            #expect(try await databases(of: server) == ["shop"])
        }
    }

    // Some tools write the database in front of the table that a key points to.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.0", "mysql/8.4", "mariadb/11.4"], [DumpExisting.replaceTables, .replaceDatabase])
    func aForeignKeyWithTheNameOfTheDatabasePointsToTheTableOfTheFile(_ runtime: String, _ existing: DumpExisting) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query(Self.family, database: "shop")
            let sql = """
                SET FOREIGN_KEY_CHECKS=0;
                DROP TABLE IF EXISTS `customers`;
                CREATE TABLE `customers` (id INT PRIMARY KEY, region INT NOT NULL, UNIQUE KEY place (region, id)) ENGINE=InnoDB;
                INSERT INTO `customers` VALUES (1,10),(3,30);
                DROP TABLE IF EXISTS `invoices`;
                CREATE TABLE `invoices` (id INT PRIMARY KEY, customer_id INT, product_id INT, KEY (customer_id), KEY (product_id),
                  CONSTRAINT invoice_customer FOREIGN KEY (customer_id) REFERENCES `shop`.`customers` (id) ON DELETE CASCADE,
                  CONSTRAINT invoice_product FOREIGN KEY (product_id) REFERENCES `shop`.`products` (id)) ENGINE=InnoDB;
                INSERT INTO `invoices` VALUES (5,3,7);

                """

            let answer = try await load(sql, into: "shop", existing: existing, on: server)

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            let parents = Set(try await foreignKeys(of: server).compactMap { row in
                let columns = row.split(separator: "\t")
                return columns[1] == "invoices" ? "\(columns[4]).\(columns[5])" : nil
            })
            #expect(parents == ["shop.customers", "shop.products"])
            #expect(try await databases(of: server) == ["shop"])
            let takesRight = await accepts("INSERT INTO invoices VALUES (6, 1, NULL)", on: server)
            let takesWrong = await accepts("INSERT INTO invoices VALUES (7, 99, NULL)", on: server)
            #expect(takesRight)
            #expect(!takesWrong)
            try await server.client.query("DELETE FROM customers WHERE id = 1", database: "shop")
            #expect(try await server.client.query("SELECT GROUP_CONCAT(id) FROM invoices", database: "shop") == "5")
            #expect(journals(of: server) == [])
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers)
    func nothingChangesWhenTheFileDoesNotFit(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query("\(Self.family) CREATE TRIGGER note_check BEFORE INSERT ON notes FOR EACH ROW SET NEW.customer_id = NEW.customer_id; CREATE TRIGGER customer_check BEFORE INSERT ON customers FOR EACH ROW SET NEW.region = NEW.region", database: "shop")
            let before = try await contents(of: server)

            let files: [(sql: String, reason: String)] = [
                ("\(Self.newFamily)INSERT INTO customers VALUES (4);\n", "Column count doesn't match value count"),
                ("-- MySQL dump 10.13  Distrib 8.4.0, for macos (arm64)\n\(Self.newFamily)", "The last line of the dump, \"Dump completed\", is not there."),
                ("CREATE TABLE customers (id VARCHAR(20) PRIMARY KEY, region INT NOT NULL, KEY (region, id)) ENGINE=InnoDB;\n", "has a foreign key to customers, and the server does not accept that key after this import."),
                ("\(Self.newFamily)CREATE VIEW NOTES AS SELECT 1 AS id;\n", "The file has a view with the name notes, and shop has a table with that name."),
                ("\(Self.newFamily)CREATE TRIGGER note_check BEFORE INSERT ON customers FOR EACH ROW SET NEW.region = 1;\n", "The file has a trigger with the name note_check, and the table notes of shop has a trigger with that name."),
            ]

            for file in files {
                let answer = try await load(file.sql, into: "shop", existing: .replaceTables, on: server)

                guard case .failure(let message) = answer else {
                    Issue.record("the import did not stop: \(answer)")
                    continue
                }
                #expect(message.hasPrefix("The dump did not load and shop did not change."))
                #expect(message.contains(file.reason))
                #expect(message.hasSuffix("Nexus saved a restore point of the old shop first."))
                #expect(try await contents(of: server) == before)
                #expect(try await databases(of: server) == ["shop"])
            }

            #expect(journals(of: server) == [])
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers)
    func nothingChangesAfterAStopByTheUser(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query(Self.family, database: "shop")
            let before = try await contents(of: server)

            async let answer = load("\(Self.newFamily)DO SLEEP(20);\n", into: "shop", existing: .replaceTables, on: server)

            while try await server.client.query("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO LIKE 'DO SLEEP%'") == "0" {
                try await Task.sleep(for: .milliseconds(50))
            }

            let task = try #require(await server.engine.runningTasks.keys.first)
            _ = await server.engine.handle(.stopTask(id: task))

            #expect(try await answer == .stopped(message: "The import of shop.sql stopped. shop did not change. Nexus saved a restore point of the old shop first."))
            #expect(try await contents(of: server) == before)
            #expect(try await databases(of: server) == ["shop"])
            #expect(journals(of: server) == [])
        }
    }

    // The other program holds a table that stays, and its key must change.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers)
    func nothingChangesWhileAnotherProgramHoldsATable(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query(Self.family, database: "shop")
            let before = try await contents(of: server)

            async let other = server.client.query("START TRANSACTION; SELECT COUNT(*) FROM notes; DO SLEEP(25)", database: "shop")
            let answer = try await load(Self.newFamily, into: "shop", existing: .replaceTables, on: server)

            guard case .failure(let message) = answer else {
                Issue.record("the import did not stop: \(answer)")
                return
            }
            #expect(message.contains("Another program holds a lock on a table"))
            #expect(try await contents(of: server) == before)
            #expect(try await databases(of: server) == ["shop"])
            _ = try await other
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers)
    func aFileWithOnlyRowsAddsThemToTheTables(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let answer = try await load("INSERT INTO `orders` (title) VALUES ('of the file');\n", into: "shop", existing: .replaceTables, on: server)

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            #expect(try await server.titles() == "first,caf\u{e9} \u{1F600},of the file")
            #expect(try await databases(of: server) == ["shop"])
            #expect(journals(of: server) == [])
        }
    }

    // The second file has statements that the loader does not know, so the client of the server loads it.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers, ["", "PREPARE more FROM 'INSERT INTO orders VALUES (3, ?)';\nSET @title = 'more';\nEXECUTE more USING @title;\n"])
    func theObjectsOfTheFileReplaceTheirOldOnesAndTheOthersStay(_ runtime: String, _ more: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query("""
                CREATE TABLE log (what VARCHAR(50)); CREATE TABLE stays (id INT); CREATE VIEW other_view AS SELECT id FROM stays; \
                CREATE TRIGGER old_trigger AFTER INSERT ON orders FOR EACH ROW INSERT INTO log VALUES ('old'); \
                CREATE TRIGGER stays_trigger AFTER INSERT ON stays FOR EACH ROW INSERT INTO log VALUES ('stays'); \
                CREATE FUNCTION answer() RETURNS INT DETERMINISTIC RETURN 1; CREATE FUNCTION other_answer() RETURNS INT DETERMINISTIC RETURN 5; \
                CREATE EVENT other_event ON SCHEDULE EVERY 1 DAY DO DELETE FROM log
                """, database: "shop")
            let sql = """
                DROP TABLE IF EXISTS `orders`;
                CREATE TABLE `orders` (`id` int NOT NULL, `title` varchar(100), PRIMARY KEY (`id`)) ENGINE=InnoDB;
                INSERT INTO `orders` VALUES (1,'one'),(2,'two');
                \(more)DELIMITER ;;
                CREATE TRIGGER `new_trigger` AFTER INSERT ON `orders` FOR EACH ROW BEGIN INSERT INTO log VALUES ('new'); END ;;
                DROP FUNCTION IF EXISTS `answer` ;;
                CREATE FUNCTION `answer`() RETURNS INT DETERMINISTIC RETURN 2 ;;
                CREATE EVENT `new_event` ON SCHEDULE EVERY 1 DAY DO DELETE FROM log ;;
                DELIMITER ;
                DROP VIEW IF EXISTS `titles`;
                CREATE VIEW `titles` AS SELECT UPPER(`title`) AS `title` FROM `orders`;

                """

            let answer = try await load(sql, into: "shop", existing: .replaceTables, on: server)
            try await server.client.query("INSERT INTO orders VALUES (9, 'nine'); INSERT INTO stays VALUES (1)", database: "shop")

            #expect(answer == .done(message: "shop.sql is loaded into shop on \(server.id). The tables of the dump replaced their old tables. The other tables stay as they were. Nexus saved a restore point of the old shop first."))
            #expect(try await server.client.query("SELECT GROUP_CONCAT(title ORDER BY title) FROM titles", database: "shop") == (more.isEmpty ? "NINE,ONE,TWO" : "MORE,NINE,ONE,TWO"))
            #expect(try await server.client.query("SELECT GROUP_CONCAT(what ORDER BY what) FROM log", database: "shop") == "new,stays")
            #expect(try await server.client.query("SELECT answer(), other_answer(), (SELECT COUNT(*) FROM other_view)", database: "shop") == "2\t5\t1")
            #expect(try await server.client.query("SELECT GROUP_CONCAT(EVENT_NAME ORDER BY EVENT_NAME) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = 'shop'") == "new_event,other_event")
            #expect(try await databases(of: server) == ["shop"])
        }
    }

    // The disk of a Mac does not tell Orders from orders. A MyISAM table moves in a statement of its own.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: servers, ["InnoDB", "MyISAM"])
    func aTableWithOtherCapitalsReplacesTheOldOne(_ runtime: String, _ engine: String) async throws {
        try await withRealServer(runtime) { server in
            try await server.client.query("CREATE TABLE Lines_Old (id INT) ENGINE=MyISAM; INSERT INTO Lines_Old VALUES (1); CREATE TABLE stays (id INT) ENGINE=MyISAM; INSERT INTO stays VALUES (5); CREATE TRIGGER old_trigger AFTER INSERT ON orders FOR EACH ROW INSERT INTO stays VALUES (6)", database: "shop")
            let sql = "CREATE TABLE `Orders` (id INT, title VARCHAR(100)) ENGINE=\(engine);\nINSERT INTO `Orders` VALUES (1,'of the file');\nCREATE TABLE `lines_old` (id INT) ENGINE=InnoDB;\nINSERT INTO `lines_old` VALUES (2),(3);\n"

            let answer = try await load(sql, into: "shop", existing: .replaceTables, on: server)
            try await server.client.query("INSERT INTO Orders VALUES (2, 'later')", database: "shop")

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            #expect(try await server.tables() == ["Orders", "lines_old", "stays", "titles"])
            #expect(try await server.titles() == "of the file,later")
            #expect(try await server.client.query("SELECT (SELECT COUNT(*) FROM lines_old), (SELECT GROUP_CONCAT(id) FROM stays)", database: "shop") == "2\t5")
            #expect(try await databases(of: server) == ["shop"])
        }
    }
}
