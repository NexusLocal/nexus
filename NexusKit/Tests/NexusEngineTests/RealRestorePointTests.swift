import Foundation
import NexusCore
import NexusDNS
import NexusIPC
import NexusRuntime
import NexusSupervisor
import NexusTestSupport
import NexusTLS
import Testing
@testable import NexusEngine

// The restore points of a real server through the requests of nexusd: save, go back, undo, the import
// with a replace, and the export. NEXUS_REAL_RUNTIMES names the runtimes folder of a Nexus install.
// docs/large-databases-test has the tests with difficult and with large databases.
extension NexusEngineTests {
    // The loader and the packer run in the nexus command. SwiftPM puts it next to the bundle of the tests.
    private static let testCommand: URL? = {
        var folder = Bundle(for: BundleToken.self).bundleURL

        for _ in 0..<5 {
            let command = folder.appending(path: "NexusTestCommand")

            if FileManager.default.isExecutableFile(atPath: command.path(percentEncoded: false)) {
                return command
            }

            folder = folder.deletingLastPathComponent()
        }

        return nil
    }()

    private final class BundleToken {}

    // nexusd makes this link at its start. A restore point needs it.
    func linkTestCommand(in paths: NexusPaths) throws {
        let link = paths.bin.appending(path: "nexus")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: paths.bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try #require(Self.testCommand))
    }

    struct RealServer {
        let engine: NexusEngine
        let client: DatabaseClient
        let paths: NexusPaths
        let id: String
        let isMySQL: Bool

        var target: RestorePointTarget { .server(.instance(id), database: "shop") }

        // The client of MariaDB does not start with a character set that has an emoji.
        func query(_ sql: String, database: String) async throws -> String {
            try await client.query(isMySQL ? "SET NAMES utf8mb4; \(sql)" : sql, database: database)
        }

        func titles() async throws -> String {
            try await query(isMySQL ? "SELECT GROUP_CONCAT(title ORDER BY id) FROM orders" : "SELECT string_agg(title, ',' ORDER BY id) FROM orders", database: "shop")
        }

        func tables() async throws -> Set<String> {
            let schema = isMySQL ? "'shop'" : "'public'"
            let names = try await client.query("SELECT table_name FROM information_schema.tables WHERE table_schema = \(schema)", database: "shop")
            return Set(names.split(separator: "\n").map(String.init))
        }

        func points() async throws -> [RestorePoint] {
            guard case .restorePoints(let list) = await engine.handle(.restorePoints(target)) else {
                throw RuntimeError.unsupported("no list of restore points")
            }

            return list.points
        }

        func goBack(to id: String) async throws -> RestoredDatabase {
            let answer = await engine.handle(.goBackToRestorePoint(id: id))

            guard case .wentBack(let restored) = answer else {
                throw RuntimeError.unsupported("the way back failed: \(answer)")
            }

            return restored
        }
    }

    func withRealServer(_ runtime: String, _ work: (RealServer) async throws -> Void) async throws {
        let id = runtime.replacing("/", with: "-")
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = NexusPaths(root: root.appending(path: "Application Support/Nexus", directoryHint: .isDirectory))
        try paths.createFolders()
        try linkRealRuntimes(in: paths, [runtime])
        try linkTestCommand(in: paths)

        var state = EngineState()
        state.ports[id] = freePort()
        state.ports[NexusEngine.dnsServiceID] = freeUDPPort()
        try JSONEncoder().encode(state).write(to: paths.config.appending(path: "state.json"))

        let engine = NexusEngine(
            paths: paths,
            helper: helper,
            certificateAuthority: CertificateAuthority(paths: paths, store: keyStore),
            systemFiles: SystemDNSFiles(
                resolverFolder: root.appending(path: "etc/resolver", directoryHint: .isDirectory),
                hostsFile: root.appending(path: "etc/hosts", directoryHint: .notDirectory)
            ),
            portIsFree: claimsFreePort
        )

        try await whileRunning(engine) {
            _ = await engine.handle(.start(service: id))
            let tools = try #require(await engine.databaseRuntime(id))
            let options = paths.run.appending(path: "test-client.cnf")
            let client = DatabaseClient(tools: tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: try await engine.port(of: tools), account: .newInstance), options: options)
            try client.prepare()
            // The standard character set of MariaDB has no emoji.
            try await client.query(tools.kind.usesMySQLProtocol ? "CREATE DATABASE shop CHARACTER SET utf8mb4" : "CREATE DATABASE shop")

            let key = tools.kind.usesMySQLProtocol ? "INT AUTO_INCREMENT" : "serial"
            let server = RealServer(engine: engine, client: client, paths: paths, id: id, isMySQL: tools.kind.usesMySQLProtocol)
            _ = try await server.query("CREATE TABLE orders (id \(key) PRIMARY KEY, title VARCHAR(100)); INSERT INTO orders (title) VALUES ('first'), ('caf\u{e9} \u{1F600}'); CREATE VIEW titles AS SELECT title FROM orders", database: "shop")
            try await work(server)
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17", "postgresql/18"])
    func aRealDatabaseGoesBackAndTheWayBackCanBeUndone(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let answer = await server.engine.handle(.saveRestorePoint(server.target, name: "Before the test"))

            guard case .restorePointSaved(let saved) = answer else {
                Issue.record("the save failed: \(answer)")
                return
            }

            try await server.client.query("DELETE FROM orders WHERE title = 'first'; CREATE TABLE extra (id INT)", database: "shop")

            let restored = try await server.goBack(to: saved.point.id)
            let titlesOfThePoint = try await server.titles()
            let tablesOfThePoint = try await server.tables()
            let undo = try #require(restored.undo)

            _ = try await server.goBack(to: undo.id)
            let titlesAfterTheUndo = try await server.titles()
            let tablesAfterTheUndo = try await server.tables()

            let removed = await server.engine.handle(.removeRestorePoint(id: saved.point.id))
            let left = try await server.points()
            let sizes = await server.engine.handle(.databaseSizes(instance: server.id))

            #expect(titlesOfThePoint == "first,caf\u{e9} \u{1F600}")
            #expect(tablesOfThePoint == ["orders", "titles"])
            #expect(titlesAfterTheUndo == "caf\u{e9} \u{1F600}")
            #expect(tablesAfterTheUndo == ["orders", "titles", "extra"])
            if case .done = removed {} else { Issue.record("the removal failed: \(removed)") }
            #expect(!left.contains { $0.id == saved.point.id })
            #expect(left.allSatisfy { $0.name == "Before going back" && $0.state == .ready })

            guard case .databaseSizes(let databases) = sizes else {
                Issue.record("no sizes: \(sizes)")
                return
            }
            #expect(databases.map(\.name) == ["shop"])
        }
    }

    // Each of these keys gives no exact value for the file with the FLOAT columns.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4"])
    func aTableWithADifficultKeyAndAFloatGoesBack(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let tables = [
                "CREATE TABLE exact (id INT PRIMARY KEY, v FLOAT)",
                "CREATE TABLE texts (k TEXT, v FLOAT, PRIMARY KEY (k(100)))",
                "CREATE TABLE names (k VARCHAR(2000), v FLOAT, PRIMARY KEY (k(100)))",
                "CREATE TABLE doubles (k DOUBLE PRIMARY KEY, v FLOAT)",
            ]
            let rows = "INSERT INTO exact VALUES (1, 16777217); INSERT INTO texts VALUES ('a', 16777217); INSERT INTO names VALUES ('a', 16777217); INSERT INTO doubles VALUES (1.1, 16777217), (1.2, 16777217)"
            try await server.client.query("\(tables.joined(separator: "; ")); \(rows)", database: "shop")

            guard case .restorePointSaved(let saved) = await server.engine.handle(.saveRestorePoint(server.target, name: nil)) else {
                Issue.record("the save failed")
                return
            }

            try await server.client.query("DELETE FROM exact; DELETE FROM doubles", database: "shop")
            _ = try await server.goBack(to: saved.point.id)

            #expect(try await server.client.query("SELECT v + 0e0 FROM exact", database: "shop") == "16777216")
            #expect(try await server.client.query("SELECT (SELECT COUNT(*) FROM texts), (SELECT COUNT(*) FROM names), (SELECT COUNT(*) FROM doubles)", database: "shop") == "1\t1\t2")
        }
    }

    // Without the helper databases, a server looks the same after an undone swap and after a complete one.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)))
    func anUndoneSwapStaysUndoneAfterAStop() async throws {
        try await withRealServer("mysql/8.4") { server in
            let work = server.paths.run.appending(path: "swap-test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let swap = MySQLSwap(tools: server.client.tools, client: server.client, command: try await server.engine.dumpFilterCommand(), work: work)
            let id = HelperDatabase.newID()
            let note = MySQLSwap.Note(instance: server.id, live: "shop", new: HelperDatabase.name(.new, id: id), old: HelperDatabase.name(.old, id: id), onlyTables: nil, settings: [], oldObjects: [], newObjects: [], lateTables: [])
            try await server.client.query("CREATE DATABASE \(note.new)")
            var written: MySQLSwap.Note?

            let first = try await swap.recover(note) { written = $0 }
            let again = try await swap.recover(try #require(written)) { _ in }
            let complete = try await swap.recover(note) { _ in }

            #expect(first == .undone)
            #expect(again == .undone)
            #expect(complete == .moved(problem: nil))
            #expect(try await !server.client.exists(note.new))
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17", "postgresql/18"])
    func aRealImportAndACopyWithAReplaceSaveARestorePointFirst(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let folder = server.paths.run.appending(path: "test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "other.sql")
            try Data("CREATE TABLE orders (id INT, title VARCHAR(100));\nINSERT INTO orders VALUES (1, 'of the file');\n".utf8).write(to: file)

            let imported = await server.engine.handle(.importDump(DumpImport(file: file.path(percentEncoded: false), target: .instance(server.id), name: "shop", existing: .replaceDatabase)))
            let titlesOfTheFile = try await server.titles()
            let point = try #require(try await server.points().first)
            _ = try await server.goBack(to: point.id)
            let titlesAfterTheWayBack = try await server.titles()

            try await server.client.query("CREATE DATABASE source")
            try await server.client.query("CREATE TABLE orders (id INT, title VARCHAR(100)); INSERT INTO orders VALUES (1, 'of the copy')", database: "source")
            let source = DatabaseServer(host: "127.0.0.1", port: server.client.endpoint.port, account: .newInstance)
            let copied = await server.engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "source", instance: server.id, name: "shop", replace: true)))
            let titlesOfTheCopy = try await server.titles()
            let copyPoint = try #require(try await server.points().first)
            _ = try await server.goBack(to: copyPoint.id)
            let titlesAfterTheSecondWayBack = try await server.titles()

            guard case .done(let message) = imported else {
                Issue.record("the import failed: \(imported)")
                return
            }
            #expect(message == "other.sql replaced the database shop on \(server.id). Nexus saved a restore point of the old shop first.")
            #expect(titlesOfTheFile == "of the file")
            #expect(point.name == "Before the import of other.sql")
            #expect(point.keptUntil != nil)
            #expect(titlesAfterTheWayBack == "first,caf\u{e9} \u{1F600}")
            if case .done = copied {} else { Issue.record("the copy failed: \(copied)") }
            #expect(titlesOfTheCopy == "of the copy")
            #expect(copyPoint.name == "Before the import of source")
            #expect(titlesAfterTheSecondWayBack == "first,caf\u{e9} \u{1F600}")
            #expect((try? FileManager.default.contentsOfDirectory(atPath: server.paths.trash.path(percentEncoded: false))) ?? [] == [])
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17", "postgresql/18"])
    func aRealExportLoadsAsANewDatabase(_ runtime: String) async throws {
        try await withRealServer(runtime) { server in
            let folder = server.paths.run.appending(path: "test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            for format in server.isMySQL ? [ExportFormat.sqlGzip, .sql] : [.sqlGzip, .sql, .postgresqlArchive] {
                let file = folder.appending(path: "shop.\(format.fileExtension)")
                let name = "loaded_\(format.rawValue)"
                let exported = await server.engine.handle(.exportDatabase(DatabaseExport(source: .database(server.target), file: file.path(percentEncoded: false), format: format)))
                let loaded = await server.engine.handle(.importDump(DumpImport(file: file.path(percentEncoded: false), target: .instance(server.id), name: name)))
                let rows = try? await server.query("SELECT title FROM titles ORDER BY title DESC", database: name)

                if case .exported = exported {} else { Issue.record("the export as \(format) failed: \(exported)") }
                if case .done = loaded {} else { Issue.record("the import of \(format) failed: \(loaded)") }
                #expect(rows == "first\ncaf\u{e9} \u{1F600}")
            }
        }
    }
}
