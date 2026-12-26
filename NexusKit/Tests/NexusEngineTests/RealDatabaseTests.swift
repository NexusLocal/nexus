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

// These tests run the real database servers. They run only when NEXUS_REAL_RUNTIMES names the
// runtimes folder of a Nexus install, for example:
// NEXUS_REAL_RUNTIMES="$HOME/Library/Application Support/Nexus/runtimes" swift test
// Each instance is new and lives in a folder in /tmp. So the instances of the user do not change.
extension NexusEngineTests {
    @Test(.enabled(if: realRuntimes != nil), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17"])
    func aRealInstanceStartsWithoutAPasswordListsItsDatabasesAndChangesItsAccount(_ runtime: String) async throws {
        let parts = runtime.split(separator: "/").map(String.init)
        let (name, line) = (parts[0], parts[1])
        let id = "\(name)-\(line)"
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = NexusPaths(root: root.appending(path: "Application Support/Nexus", directoryHint: .isDirectory))
        try paths.createFolders()

        let link = paths.runtime(name, line: line)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(filePath: Self.realRuntimes!).appending(path: runtime))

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
            let tools = try #require(await engine.databaseRuntime(id))
            let port = try await engine.port(of: tools)
            let work = paths.run.appending(path: "test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let started = await engine.handle(.start(service: id))

            func client(_ account: DatabaseAccount) throws -> DatabaseClient {
                let client = DatabaseClient(tools: tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: port, account: account), options: work.appending(path: "\(UUID().uuidString).cnf"))
                try client.prepare()
                return client
            }

            let before = await engine.handle(.databaseSizes(instance: id))
            _ = try? await client(.newInstance).query("CREATE DATABASE nexus_test")

            if tools.kind.usesMySQLProtocol {
                #expect(try await client(.newInstance).query("SELECT @@tmpdir") == paths.run.appending(path: "\(id).tmp").path(percentEncoded: false))
            }

            let after = await engine.handle(.databaseSizes(instance: id))
            let changed = await engine.handle(.setAccount(instance: id, account: DatabaseAccount(user: "nexus", password: "s3cret'pw")))
            let newAccountWorks = try? await client(DatabaseAccount(user: "nexus", password: "s3cret'pw")).query("SELECT 1")
            let oldAccountFails = (try? await client(.newInstance).query("SELECT 1")) == nil
            let changedBack = await engine.handle(.setAccount(instance: id, account: .newInstance))
            let noPasswordWorks = try? await client(.newInstance).query("SELECT 1")

            if case .done = started {} else { Issue.record("the start failed: \(started)") }
            #expect(before == .databaseSizes([]))
            guard case .databaseSizes(let sizes) = after else {
                Issue.record("no sizes: \(after)")
                return
            }
            #expect(sizes.map(\.name) == ["nexus_test"])
            #expect(sizes.allSatisfy { $0.bytes >= 0 })
            if case .done = changed {} else { Issue.record("the account did not change: \(changed)") }
            #expect(newAccountWorks == "1")
            #expect(oldAccountFails)
            if case .done = changedBack {} else { Issue.record("the account did not change back: \(changedBack)") }
            #expect(noPasswordWorks == "1")
            #expect(await engine.stateStore.current().databaseAccounts[id] == .newInstance)
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)), arguments: ["mysql/8.4", "mariadb/11.4", "postgresql/17"])
    func aRealCopyShowsItsProgressAndAStoppedCopyLeavesNoDatabase(_ runtime: String) async throws {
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
            let tools = try #require(await engine.databaseRuntime(id))
            let port = try await engine.port(of: tools)
            let work = paths.run.appending(path: "test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            _ = await engine.handle(.start(service: id))
            let client = DatabaseClient(tools: tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: port, account: .newInstance), options: work.appending(path: "client.cnf"))
            try client.prepare()

            try await client.query("CREATE DATABASE nexus_source")
            if tools.kind.usesMySQLProtocol {
                try await client.query("CREATE TABLE items (id INT AUTO_INCREMENT PRIMARY KEY, v VARCHAR(200))", database: "nexus_source")
                try await client.query("INSERT INTO items (v) SELECT REPEAT('x', 100) FROM information_schema.COLUMNS a, information_schema.COLUMNS b LIMIT 300000", database: "nexus_source")
            } else {
                try await client.query("CREATE TABLE items (id serial PRIMARY KEY, v text); INSERT INTO items (v) SELECT repeat('x', 100) FROM generate_series(1, 300000)", database: "nexus_source")
            }

            let source = DatabaseServer(host: "127.0.0.1", port: port, account: .newInstance)
            let listed = await engine.handle(.sourceDatabases(source: source, instance: id))
            let tasks = EventRecorder { $0.tasks }
            tasks.record(await engine.events())

            // The estimate of the size runs next to the copy. So the first parts of the copy can come
            // before the total.
            func estimated(_ copy: String) -> (TaskList) -> Bool {
                { list in
                    list.tasks.contains { task in
                        task.work == .copyDatabase(database: "nexus_source", instance: id, name: copy)
                            && task.completed > 0
                            && (task.total ?? 0) > 0
                            && task.tableCount == 1
                            && (!tools.kind.usesMySQLProtocol || task.table == "items")
                    }
                }
            }

            func runs(_ copy: String) -> (TaskList) -> Bool {
                { list in list.tasks.contains { $0.work == .copyDatabase(database: "nexus_source", instance: id, name: copy) } }
            }

            let copied = await engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "nexus_source", instance: id, name: "nexus_copy")))
            let progress = await tasks.next(where: estimated("nexus_copy"))?.tasks.first

            // A copy of 300,000 rows can end before the stop. A lock of the table holds the dump of
            // the source until the stop.
            let lock = try DatabaseSession(client)
            defer { lock.close() }
            try lock.send(tools.kind.usesMySQLProtocol
                ? "LOCK TABLES nexus_source.items WRITE;\nSELECT 'locked';"
                : "\\c nexus_source\nBEGIN;\nLOCK TABLE items IN ACCESS EXCLUSIVE MODE;\nSELECT 'locked';")
            try #require(await lock.lines(until: "locked", within: .seconds(10)) != nil)

            let stoppedCopy = Task { await engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "nexus_source", instance: id, name: "nexus_stopped"))) }
            let running = await tasks.next(where: runs("nexus_stopped"))?.tasks.first
            let created = try await eventually { try await client.exists("nexus_stopped") }
            try #require(created)
            let second = await engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "nexus_source", instance: id, name: "nexus_stopped", replace: true)))
            let stop = await engine.handle(.stopTask(id: running?.id ?? ""))
            let stopped = await stoppedCopy.value

            // A stop at the begin of a copy can come during the create of its database.
            var early: [NexusResponse] = []

            for number in 1...3 {
                let name = "nexus_early_\(number)"
                let copy = Task { await engine.handle(.copyDatabase(DatabaseCopy(source: source, database: "nexus_source", instance: id, name: name))) }
                let begun = await tasks.next(where: runs(name))?.tasks.first
                _ = await engine.handle(.stopTask(id: begun?.id ?? ""))
                early.append(await copy.value)
            }

            lock.close()
            let after = await engine.handle(.databaseSizes(instance: id))

            guard case .databaseSizes(let sources) = listed, case .databaseSizes(let databases) = after else {
                Issue.record("no database lists: \(listed) \(after)")
                return
            }
            #expect(sources.map(\.name) == ["nexus_source"])
            if case .done = copied {} else { Issue.record("the copy failed: \(copied)") }
            #expect(progress?.total ?? 0 > 0)
            #expect(progress?.tableCount == 1)
            #expect(progress?.table == (tools.kind.usesMySQLProtocol ? "items" : nil))
            #expect(second == .failure(message: "A copy into nexus_stopped on \(id) runs already. Wait until it ends, or stop it."))
            #expect(stop == .done(message: "The task stops."))
            #expect(stopped == .stopped(message: "The copy of nexus_source stopped. \(id) has no database nexus_stopped."))
            #expect(early == (1...3).map { .stopped(message: "The copy of nexus_source stopped. \(id) has no database nexus_early_\($0).") })
            #expect(databases.map(\.name) == ["nexus_copy", "nexus_source"])
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(2)), arguments: [("mysql/8.4", true), ("mysql/8.4", false), ("postgresql/17", true)])
    func aRealImportKeepsTheRowsThatLookLikeSQLAndRunsNoCommandOfTheFile(_ runtime: String, _ hasLoader: Bool) async throws {
        let id = runtime.replacing("/", with: "-")
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = NexusPaths(root: root.appending(path: "Application Support/Nexus", directoryHint: .isDirectory))
        try paths.createFolders()
        try linkRealRuntimes(in: paths, [runtime])

        if hasLoader {
            try linkTestCommand(in: paths)
        }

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
        let mysql = """
            /*M!999999\\- enable the sandbox mode */
            -- MariaDB dump
            CREATE TABLE `notes` (
              `note` varchar(100) COLLATE utf8mb4_uca1400_ai_ci
            ) ENGINE=Aria PAGE_CHECKSUM=1;
            INSERT INTO `notes` VALUES
            ('ENGINE=Aria PAGE_CHECKSUM=1'),
            ('x DEFAULT uuid() utf8mb4_uca1400_ai_ci');
            INSERT INTO `notes` VALUES ('y\r
            z');
            DELIMITER ;;\r
            CREATE PROCEDURE `clean`()
            BEGIN
              SELECT 1;
            END ;;\r
            DELIMITER ;\r

            """
        let postgres = #"""
            -- PostgreSQL database dump
            \restrict keyOfTheFile
            CREATE TABLE public.notes (
                note text
            );
            ALTER TABLE public.notes OWNER TO nobody_here;
            COPY public.notes (note) FROM stdin;
            CREATE DATABASE book
            GRANT ALL ON shop TO me;
            REVOKE it
            SET transaction_timeout x
            \.
            GRANT ALL ON TABLE public.notes TO nobody_here;
            -- PostgreSQL database dump complete
            \unrestrict keyOfTheFile

            """#

        try await whileRunning(engine) {
            _ = await engine.handle(.start(service: id))
            let tools = try #require(await engine.databaseRuntime(id))
            let work = paths.run.appending(path: "test", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let client = DatabaseClient(tools: tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: try await engine.port(of: tools), account: .newInstance), options: work.appending(path: "client.cnf"))
            try client.prepare()
            let file = work.appending(path: "notes.sql")
            try Data((tools.kind.usesMySQLProtocol ? mysql : postgres).utf8).write(to: file)

            let answer = await engine.handle(.importDump(DumpImport(file: file.path(percentEncoded: false), target: .instance(id), name: "notes")))
            let rows = try await client.query("SELECT note FROM notes ORDER BY note", database: "notes")

            let mark = work.appending(path: "made-by-the-file")
            let command = work.appending(path: "command.sql")
            try Data("SELECT 1;\n\\! touch \(mark.path(percentEncoded: false))\n".utf8).write(to: command)
            let refused = await engine.handle(.importDump(DumpImport(file: command.path(percentEncoded: false), target: .instance(id), name: "command")))

            if case .done = answer {} else { Issue.record("the import failed: \(answer)") }
            #expect(rows == (tools.kind.usesMySQLProtocol
                ? "ENGINE=Aria PAGE_CHECKSUM=1\nx DEFAULT uuid() utf8mb4_uca1400_ai_ci\ny\r\\nz"
                : "CREATE DATABASE book\nGRANT ALL ON shop TO me;\nREVOKE it\nSET transaction_timeout x"))
            if case .failure = refused {} else { Issue.record("the command of the file did not stop the import: \(refused)") }
            #expect(!FileManager.default.fileExists(atPath: mark.path(percentEncoded: false)))
        }
    }
}
