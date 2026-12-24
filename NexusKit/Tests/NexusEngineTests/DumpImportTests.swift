import Foundation
import NexusCore
import Testing
@testable import NexusEngine

struct DumpImportTests {
    @Test func replaceTablesDropsEachTableOfTheDumpFirst() throws {
        let result = try run("/usr/bin/sed", ["-E", NexusEngine.replaceTablesFilter], input: """
            CREATE TABLE `users` (
            create table if not exists `orders` (
            INSERT INTO `users` VALUES (1,'CREATE TABLE `x`');
            """)

        #expect(result == """
            DROP TABLE IF EXISTS `users`; CREATE TABLE `users` (
            DROP TABLE IF EXISTS `orders`; CREATE TABLE `orders` (
            INSERT INTO `users` VALUES (1,'CREATE TABLE `x`');
            """)
    }

    @Test func theFiltersOfAnImportWorkTogether() throws {
        let filter = NexusEngine.importFilter(prefix: nil, toMySQL: true, replacesTables: true)

        let result = try run("/usr/bin/sed", ["-E", filter], input: """
            USE `production`;
            CREATE TABLE `users` (
            """)

        #expect(result == "DROP TABLE IF EXISTS `users`; CREATE TABLE `users` (")
    }

    @Test func theRowsAndTheProceduresOfAMySQLDumpStayAsTheyAre() throws {
        let filter = NexusEngine.importFilter(prefix: nil, toMySQL: true, replacesTables: true)
        let kept = """
            INSERT INTO `notes` VALUES
            (1,'ENGINE=Aria and DEFAULT uuid()'),
            use the form;
            DELIMITER ;;
            CREATE PROCEDURE `clean`()
            BEGIN
            CREATE TABLE IF NOT EXISTS `report` (id INT);
              DROP DATABASE IF EXISTS old_shop;
            END ;;
            DELIMITER ;
            """

        let result = try run("/usr/bin/sed", ["-E", filter], input: """
            \(kept)
            use production;
            DROP DATABASE production;
            CREATE TABLE `users` (
            """)

        #expect(result == "\(kept)\nDROP TABLE IF EXISTS `users`; CREATE TABLE `users` (")
    }

    @Test func theRowsAndTheFunctionsOfAPostgreSQLDumpStayAsTheyAre() throws {
        let kept = #"""
            CREATE FUNCTION public.open_door() RETURNS void
                LANGUAGE plpgsql
                AS $$
            BEGIN
            GRANT SELECT ON public.notes TO reader;
            END;
            $$;
            CREATE FUNCTION public.one() RETURNS integer LANGUAGE sql AS $_$ SELECT 1 $_$;
            COPY public.notes (note) FROM stdin;
            GRANT ALL ON shop TO me;
            REVOKE it
            CREATE DATABASE book
            SET transaction_timeout x
            ALTER my name OWNER TO me;
            \\connect is a word
            \.
            INSERT INTO public.notes VALUES ('two lines
            REVOKE ALL ON shop FROM me;
            CREATE TABLE public.users (id integer);
            """#

        let result = try run("/usr/bin/sed", ["-E", NexusEngine.postgresFilter], input: #"""
            \#(kept)
            ALTER TABLE public.notes OWNER TO forge;
            GRANT ALL ON TABLE public.notes TO forge;
            REVOKE ALL ON SCHEMA public FROM PUBLIC;
            \connect production
            """#)

        #expect(result == kept)
    }

    @Test func aPlainDumpOfPostgreSQLStaysInItsDatabaseAndNeedsNoRoles() throws {
        let result = try run("/usr/bin/sed", ["-E", NexusEngine.postgresFilter], input: #"""
            SET transaction_timeout = 0;
            \connect production
            CREATE DATABASE production WITH TEMPLATE = template0;
            CREATE TABLE public.users (
            ALTER TABLE public.users OWNER TO forge;
            GRANT ALL ON SCHEMA public TO forge;
            COPY public.users (id) FROM stdin;
            """#)

        #expect(result == """
            CREATE TABLE public.users (
            COPY public.users (id) FROM stdin;
            """)
    }

    @Test func eachKindOfFileGivesTheSQLOfItsDump() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-dump-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let sql = "CREATE TABLE `users` (id int);\n"
        try Data(sql.utf8).write(to: folder.appending(path: "shop.sql"))
        _ = try run("/bin/bash", ["-c", "cd \"$1\" && /usr/bin/gzip -k shop.sql && /usr/bin/zip -q backup.zip shop.sql.gz && /usr/bin/tar -czf backup.tar.gz shop.sql", "make", folder.path(percentEncoded: false)])

        let cases: [(String, String?)] = [("shop.sql", nil), ("shop.sql.gz", nil), ("backup.zip", "shop.sql.gz"), ("backup.tar.gz", "shop.sql")]

        for (name, dump) in cases {
            let file = folder.appending(path: name).path(percentEncoded: false)
            let container = DumpContainer.of(name)

            if let list = container.listArguments {
                let entries = try run(list[0], Array(list.dropFirst()) + [file]).split(whereSeparator: \.isNewline).map(String.init)
                #expect(DumpArchive.dumps(in: entries) == [dump].compactMap { $0 })
            }

            #expect(try run("/bin/bash", ["-c", container.readerScript(dump: dump), "reader", file] + [dump].compactMap { $0 }) == sql.trimmingCharacters(in: .newlines))
        }
    }

    @Test func theDumpFileOfASiteMustBeAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-site-dump-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appending(path: "shop.sql")
        try Data("CREATE TABLE `users` (id int);\n".utf8).write(to: file)

        #expect(try NexusEngine.workspaceDumpPath("  ") == nil)
        #expect(try NexusEngine.workspaceDumpPath(file.path(percentEncoded: false)) == file.standardizedFileURL.path(percentEncoded: false))
        #expect(throws: Error.self) { try NexusEngine.workspaceDumpPath(folder.path(percentEncoded: false)) }
        #expect(throws: Error.self) { try NexusEngine.workspaceDumpPath(folder.appending(path: "gone.sql").path(percentEncoded: false)) }
    }

    @Test func aCompressedDumpTellsTheSizeOfItsSQL() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-size-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let sql = String(repeating: "INSERT INTO `users` VALUES (1,'Ann');\n", count: 500)
        let file = folder.appending(path: "shop.sql")
        try Data(sql.utf8).write(to: file)
        _ = try run("/usr/bin/gzip", ["-k", file.path(percentEncoded: false)])

        #expect(await NexusEngine.sqlSize(of: file, container: .plain) == Int64(sql.utf8.count))
        #expect(await NexusEngine.sqlSize(of: folder.appending(path: "shop.sql.gz"), container: .gzip) == Int64(sql.utf8.count))
        #expect(await NexusEngine.sqlSize(of: file, container: .zip) == nil)
    }

    @Test func onlyASiteOffersTheDumpFile() {
        #expect(WorkspaceDatabaseChoice(.dump) == .dump)
        #expect(WorkspaceDatabaseChoice.dump.kind == .dump)
        #expect(!WorkspaceDatabaseKind.defaultChoices.contains(.dump))
        #expect(WorkspaceDatabaseKind.dump.startsEmpty)
        #expect(!WorkspaceDatabaseKind.copy.startsEmpty)
    }

    @Test func theTablesOfADumpComeInTheirOrderAndOnce() {
        let mysql = "CREATE TABLE `users`\nCREATE TABLE IF NOT EXISTS `orders`\nCREATE TABLE `users`\n"
        let postgres = "CREATE TABLE public.users\nCREATE TABLE audit.events\n"

        #expect(NexusEngine.tableNames(in: mysql) == ["users", "orders"])
        #expect(NexusEngine.tableNames(in: postgres) == ["users", "audit.events"])
    }

    @Test(arguments: [
        ("--\n-- PostgreSQL database dump\n--\nSELECT 1;\n", "PostgreSQL database dump complete"),
        ("--\r\n-- PostgreSQL database dump\r\n--\r\nSELECT 1;\r\n", "PostgreSQL database dump complete"),
        ("--\n-- PostgreSQL database cluster dump\n--\nSELECT 1;\n", "PostgreSQL database cluster dump complete"),
        ("-- MySQL dump 10.13  Distrib 8.4.0\nSELECT 1;\n", "Dump completed"),
        ("/*M!999999\\- enable the sandbox mode */ \n-- MariaDB dump 10.19\nSELECT 1;\n", "Dump completed"),
        ("-- phpMyAdmin SQL Dump\nSELECT 1;\n", nil),
        ("SELECT '-- MySQL dump ';\n", nil),
    ] as [(String, String?)])
    func aDumpOfAToolWithoutItsLastLineIsNotComplete(_ dump: String, _ line: String?) {
        let cut = DumpEnd()
        let whole = DumpEnd()

        for part in dump.utf8.map({ Data([$0]) }) {
            cut.read(part)
            whole.read(part)
        }

        cut.read(Data(repeating: UInt8(ascii: " "), count: 200_000))
        whole.read(Data(repeating: UInt8(ascii: " "), count: 200_000))
        whole.read(Data("-- \(line ?? "") on 2026-12-24\n".utf8))

        #expect(cut.missingLine == line)
        #expect(whole.missingLine == nil)
    }

    @Test func aSecondDumpInTheSameSecondGetsItsOwnFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexus-trash-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = NexusEngine.freeFile(named: "2026-11-09-195940-mysql-8.4-shop", extension: "sql.gz", in: folder)
        try Data().write(to: first)
        let second = NexusEngine.freeFile(named: "2026-11-09-195940-mysql-8.4-shop", extension: "sql.gz", in: folder)
        try Data().write(to: second.deletingLastPathComponent().appending(path: "\(second.lastPathComponent).partial"))
        let third = NexusEngine.freeFile(named: "2026-11-09-195940-mysql-8.4-shop", extension: "sql.gz", in: folder)

        #expect(first.lastPathComponent == "2026-11-09-195940-mysql-8.4-shop.sql.gz")
        #expect(second.lastPathComponent == "2026-11-09-195940-mysql-8.4-shop-2.sql.gz")
        #expect(third.lastPathComponent == "2026-11-09-195940-mysql-8.4-shop-3.sql.gz")
    }

    private func run(_ program: String, _ arguments: [String], input: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        let output = Pipe()
        let stdin = Pipe()
        process.standardOutput = output
        process.standardInput = stdin
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data((input.map { $0 + "\n" } ?? "").utf8))
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
