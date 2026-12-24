import Foundation
import Testing
@testable import NexusSQL

struct DumpPackerTests {
    private func pack(_ text: String, plan: DumpPackPlan, part: Int = 7) throws -> [UInt8] {
        var output: [UInt8] = []
        let packer = try DumpPacker(plan: plan) { output += $0 }
        let bytes = Array(text.utf8)

        for start in stride(from: 0, to: bytes.count, by: part) {
            try Array(bytes[start..<min(start + part, bytes.count)]).withUnsafeBytes { try packer.feed($0) }
        }

        try packer.finish()
        return output
    }

    private func export(_ text: String, part: Int = 7) throws -> String {
        String(decoding: try pack(text, plan: DumpPackPlan(compresses: false, isForOtherServers: true), part: part), as: UTF8.self)
    }

    private func run(_ program: String, _ arguments: [String]) throws -> (output: Data, status: Int32) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (data, process.terminationStatus)
    }

    @Test(arguments: [0, 1, GzipWriter.blockSize - 1, GzipWriter.blockSize, GzipWriter.blockSize * 3 + 17])
    func gzipReadsTheSameBytesAgain(_ size: Int) throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "nexus-gzip-\(UUID().uuidString).gz")
        defer { try? FileManager.default.removeItem(at: file) }
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<size).map { $0 % 3 == 0 ? UInt8.random(in: 0...255, using: &generator) : UInt8($0 % 40) }
        var output: [UInt8] = []

        let writer = try GzipWriter { output += $0 }
        try writer.append(bytes)
        try writer.finish()
        try Data(output).write(to: file)

        let test = try run("/usr/bin/gzip", ["-t", file.path(percentEncoded: false)])
        let read = try run("/usr/bin/gzip", ["-dc", file.path(percentEncoded: false)])
        #expect(test.status == 0)
        #expect(read.output == Data(bytes))
    }

    @Test func gzipFindsAFileThatIsCutOffBetweenTwoBlocks() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "nexus-gzip-\(UUID().uuidString).gz")
        defer { try? FileManager.default.removeItem(at: file) }
        var parts: [[UInt8]] = []

        let writer = try GzipWriter { parts.append($0) }
        try writer.append([UInt8](repeating: 7, count: GzipWriter.blockSize * 3))
        try writer.finish()
        try Data(parts.dropLast(2).joined()).write(to: file)

        #expect(try run("/usr/bin/gzip", ["-t", file.path(percentEncoded: false)]).status != 0)
    }

    @Test func aDumpWithoutItsLastLineIsNotComplete() throws {
        let plan = DumpPackPlan(firstLine: "ALTER DATABASE CHARACTER SET utf8mb4;", compresses: false, lastLine: "-- Dump completed")

        #expect(String(decoding: try pack("SELECT 1;\n-- Dump completed on 2026-12-24\n", plan: plan), as: UTF8.self) == """
            ALTER DATABASE CHARACTER SET utf8mb4;
            SELECT 1;
            -- Dump completed on 2026-12-24

            """)
        #expect(throws: DumpPackFailure.self) {
            try pack("SELECT 1;\n", plan: plan)
        }
    }

    @Test(arguments: [1, 7, 64, 100_000])
    func anExportNamesNoUserOfThisServer(_ part: Int) throws {
        let kept = #"""
            -- MySQL dump 10.13
            /*!40101 SET NAMES utf8mb4 */;
            CREATE TABLE `t` (
              `note` text COMMENT 'nextval(`shop`.`seq`) DEFINER=`root`@`localhost`'
            );
            INSERT INTO `t` VALUES ('it''s; CREATE DEFINER=`root`@`localhost` VIEW `x`'),('
            /*!50013 DEFINER=`root`@`localhost` SQL SECURITY DEFINER */
            ');

            """#
        let text = #"""
            /*!50001 CREATE ALGORITHM=UNDEFINED */
            /*!50013 DEFINER=`root`@`localhost` SQL SECURITY DEFINER */
            /*!50001 VIEW `v` AS select 'DEFINER=`a`@`b`' AS `x` */;
            DELIMITER ;;
            /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `first` BEFORE INSERT ON `t` FOR EACH ROW BEGIN
              SET NEW.note = 'CREATE DEFINER=`root`@`localhost` PROCEDURE; x';
            END */;;
            CREATE DEFINER="root"@"localhost" PROCEDURE "p"()
            SELECT 'DEFINER=`root`@`localhost`' ;;
            CREATE DEFINER=`root`@`localhost` FUNCTION `f`() RETURNS int
            RETURN 1 ;;
            DELIMITER ;

            """#
        let expected = #"""
            /*!50001 CREATE ALGORITHM=UNDEFINED */
            /*!50013 SQL SECURITY DEFINER */
            /*!50001 VIEW `v` AS select 'DEFINER=`a`@`b`' AS `x` */;
            DELIMITER ;;
            /*!50003 CREATE*/ /*!50003 TRIGGER `first` BEFORE INSERT ON `t` FOR EACH ROW BEGIN
              SET NEW.note = 'CREATE DEFINER=`root`@`localhost` PROCEDURE; x';
            END */;;
            CREATE PROCEDURE "p"()
            SELECT 'DEFINER=`root`@`localhost`' ;;
            CREATE FUNCTION `f`() RETURNS int
            RETURN 1 ;;
            DELIMITER ;

            """#

        #expect(try export(kept + text, part: part) == kept + expected)
    }

    @Test(arguments: ["", "ALTER DATABASE CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;\n"], [1, 7, 4096])
    func anExportOfMariaDBHasNoSandboxLineAndNoDatabaseOfASequence(_ firstLine: String, _ part: Int) throws {
        let text = firstLine + #"""
            /*M!999999\- enable the sandbox mode */
            -- MariaDB dump 10.19
            CREATE TABLE `invoices` (
              `id` bigint(20) NOT NULL DEFAULT nextval(`shop`.`invoice_seq`),
              PRIMARY KEY (`id`)
            );

            """#

        #expect(try export(text, part: part) == firstLine + """
            -- MariaDB dump 10.19
            CREATE TABLE `invoices` (
              `id` bigint(20) NOT NULL DEFAULT nextval(`invoice_seq`),
              PRIMARY KEY (`id`)
            );

            """)
    }

    @Test(arguments: [
        ("--\n-- PostgreSQL database dump\n--\nSELECT 1;\n", "PostgreSQL database dump complete"),
        ("--\r\n-- PostgreSQL database dump\r\n--\r\nSELECT 1;\r\n", "PostgreSQL database dump complete"),
        ("--\n-- PostgreSQL database cluster dump\n--\nSELECT 1;\n", "PostgreSQL database cluster dump complete"),
        ("-- MySQL dump 10.13  Distrib 8.4.0\nSELECT 1;\n", "Dump completed"),
        ("/*M!999999\\- enable the sandbox mode */ \n-- MariaDB dump 10.19\nSELECT 1;\n", "Dump completed"),
        ("-- phpMyAdmin SQL Dump\nSELECT 1;\n", nil),
        ("SELECT '-- MySQL dump ';\n", nil),
    ] as [(String, String?)], [1_000, 40_000, 200_000])
    func aDumpOfAToolWithoutItsLastLineIsNotComplete(_ dump: (text: String, line: String?), _ part: Int) {
        let cut = DumpEnd()
        let whole = DumpEnd()

        for byte in dump.text.utf8 {
            cut.read(Data([byte]))
            whole.read(Data([byte]))
        }

        for _ in 1...(400_000 / part) {
            cut.read(Data(repeating: UInt8(ascii: " "), count: part))
            whole.read(Data(repeating: UInt8(ascii: " "), count: part))
        }

        whole.read(Data("-- \(dump.line ?? "") on 2026-12-24\n".utf8))

        #expect(cut.missingLine == dump.line)
        #expect(whole.missingLine == nil)
    }

    @Test func aRoutineWithoutBackslashEscapesEndsAtItsOwnDelimiter() throws {
        let text = #"""
            SET @saved_sql_mode = @@sql_mode ;
            SET sql_mode = 'ANSI_QUOTES,NO_BACKSLASH_ESCAPES' ;
            DELIMITER ;;
            CREATE DEFINER=`root`@`localhost` PROCEDURE `a`()
            SELECT 'c:\' ;;
            DELIMITER ;
            SET sql_mode = @saved_sql_mode ;
            INSERT INTO `t` VALUES ('it\'s; CREATE');
            CREATE DEFINER=`root`@`localhost` VIEW `v` AS SELECT 1;

            """#

        let result = try export(text)
        #expect(!result.contains("DEFINER"))
        #expect(result.contains(#"SELECT 'c:\' ;;"#))
        #expect(result.contains(#"('it\'s; CREATE');"#))
    }
}
