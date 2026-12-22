import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces
import Testing
@testable import NexusEngine

private extension NexusEngine {
    var setupWork: (commands: Int, waiting: Int) {
        (runningCommands.count, waitingSetups.count)
    }

    func endYarnInstall() {
        yarnInstallRuns = false
    }

    var spareCloneCounts: [String: Int] {
        spareClones.mapValues(\.count)
    }

    func keepSpareCloneOlderThanItsAge(_ folder: String, of instance: String) {
        spareClones[instance, default: []].append(SpareClone(folder: RealPath.trimmed(folder), madeAt: .now - NexusEngine.spareCloneAge - .seconds(1)))
    }

    func noteWorkspaceAddedBeforeTheRecentTime(_ name: String, key: String) {
        addedWorkspaces[key, default: []].append(AddedWorkspace(name: name, addedAt: .now - NexusEngine.recentWorkspaceTime - .seconds(1)))
    }
}

// The setups of more workspaces at the same time (issue #24). The start of each setup runs one at
// a time. The rest runs for at most setupLimit workspaces at the same time.
extension NexusEngineTests {
    private func write(_ text: String, to path: String, in folder: URL) throws {
        let file = folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    // A site that is no Laravel application, with a vendor folder that git ignores. The folder has
    // old times, as in a checkout that is in use.
    private func siteWithVendor(in root: URL) async throws -> URL {
        let shop = try await repository(in: root)
        try write("vendor\nran.txt\n", to: ".gitignore", in: shop)
        try await git("add", "-A", in: shop)
        try await git("commit", "-q", "-m", "files", in: shop)
        try write("<?php", to: "vendor/autoload.php", in: shop)
        try write("{}", to: "vendor/laravel/framework/composer.json", in: shop)

        let vendor = shop.appending(path: "vendor", directoryHint: .isDirectory)
        let items = FileManager.default.enumerator(at: vendor, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        let old = timespec(tv_sec: Int(Date().timeIntervalSince1970) - 3600, tv_nsec: 0)

        for item in items + [vendor] {
            _ = utimensat(AT_FDCWD, item.path(percentEncoded: false), [old, old], AT_SYMLINK_NOFOLLOW)
        }

        return shop
    }

    private func setupEngine(root: URL, shop: URL, commands: [String], limit: Int = 3, quiet: Duration = .zero, activity: ActivityLog? = nil) async throws -> NexusEngine {
        var state = EngineState()
        state.sites = [Site(host: "shop.test", folder: shop, php: "8.4", workspaceCommands: commands)]
        let engine = try makeSiteEngine(root: root, state: state, activity: activity, workspaceFolderQuiet: quiet, setupLimit: limit)
        try await settle(engine)
        return engine
    }

    private func addWorktrees(_ names: [String], in root: URL, of shop: URL) async throws {
        for name in names {
            try await git("worktree", "add", "-q", "-b", name, root.appending(path: name).path(percentEncoded: false), in: shop)
        }
    }

    private func records(_ engine: NexusEngine, of shop: URL) async -> [Workspace] {
        await engine.stateStore.current().worktrees[RealPath.of(shop)]?.workspaces ?? []
    }

    // The highest numbers during the work of the engine, read each 5 ms.
    private func highestNumbers(of engine: NexusEngine, until ended: @escaping @Sendable () async -> Bool) async throws -> (rests: Int, setups: Int, commands: Int) {
        var highest = (rests: 0, setups: 0, commands: 0)

        while await !ended() {
            highest.rests = max(highest.rests, await engine.setupRests)
            highest.setups = max(highest.setups, await engine.runningSetups.count)
            highest.commands = max(highest.commands, await engine.runningCommands.count)
            try await Task.sleep(for: .milliseconds(5))
        }

        return highest
    }

    @Test(.timeLimit(.minutes(1)))
    func eachNewWorkspaceGetsItsStartAtOnceAndTheRestRunsForThreeAtTheSameTime() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let engine = try await setupEngine(root: root, shop: shop, commands: ["echo {port:scout} > ran.txt", "sleep 2"])
        let names = ["one", "two", "three", "four", "five"]

        try await whileRunning(engine) {
            try await addWorktrees(names, in: root, of: shop)
            await engine.reconcileWorkspaces()

            while await engine.waitingSetups.count < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }

            // The clone of the files runs next to the setup. It ends long before a place is free.
            while !names.allSatisfy({ exists(root.appending(path: "\($0)/vendor/autoload.php")) }) {
                try await Task.sleep(for: .milliseconds(5))
            }

            // Two setups wait for a place. Each workspace has its port and its files already.
            let started = await records(engine, of: shop)

            #expect(await engine.waitingSetups.count == 2)
            #expect(await engine.setupRests == 3)
            #expect(started.map(\.state) == Array(repeating: .preparing, count: 5))
            #expect(Set(started.compactMap { $0.ports["scout"] }).count == 5)

            let highest = try await highestNumbers(of: engine) { await !engine.workspaceWorkRuns }
            let finished = await records(engine, of: shop)

            #expect(highest.rests == 3)
            #expect(highest.commands <= 3)
            #expect(finished.map(\.state) == Array(repeating: .ready, count: 5))
            #expect(await engine.runningSetups.isEmpty)
            #expect(await engine.waitingSetups.isEmpty)

            for workspace in finished {
                let port = try #require(workspace.ports["scout"])

                #expect(try String(contentsOf: URL(filePath: "\(workspace.worktree)/ran.txt"), encoding: .utf8) == "\(port)\n")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func withALimitOfOneTheRestOfTheSetupsRunsOneAfterTheOther() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let engine = try await setupEngine(root: root, shop: shop, commands: ["sleep 0.3"], limit: 1)

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two", "three"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            let highest = try await highestNumbers(of: engine) { await !engine.workspaceWorkRuns }

            #expect(highest.rests == 1)
            #expect(highest.commands == 1)
            #expect(highest.setups == 3)
            #expect(await records(engine, of: shop).map(\.state) == Array(repeating: .ready, count: 3))
        }
    }

    @Test func theLineOfAStartNamesEachStepInTheOrderOfItsBegin() {
        let begin = ContinuousClock.now
        let step = { (name: String, began: Int, time: Int) in
            SetupStepTime(step: name, began: begin + .milliseconds(began), time: .milliseconds(time))
        }
        let steps = [
            step("the sync of the programs", 0, 120),
            step("the configuration", 120, 1420),
            step("the background processes", 1540, 300),
            step("git", 1540, 60),
            step("Redis", 1600, 90),
            step("the sync of the programs", 2650, 180),
            step("the freeze of mysql-8.4", 1890, 760),
            step("the plan", 1540, 20),
        ]

        #expect(NexusEngine.startTimeText("fix", total: .milliseconds(2830), steps: steps) == "The start of the setup of the workspace fix took 2.8 s: the sync of the programs 0.1 s, the configuration 1.4 s, the background processes 0.3 s, git 0.1 s, Redis 0.1 s, the freeze of mysql-8.4 0.8 s, the sync of the programs 0.2 s.")
        #expect(NexusEngine.startTimeText("fix", total: .milliseconds(30), steps: [step("git", 0, 20)]) == "The start of the setup of the workspace fix took 0.0 s.")
        #expect(NexusEngine.startTimeText("fix", total: .milliseconds(30), steps: [], afterAdd: .milliseconds(4310)) == "The start of the setup of the workspace fix took 0.0 s. It began 4.3 s after Nexus added the workspace.")
    }

    @Test func theLineOfAnInstallFolderInPlaceNamesTheTimeSinceTheBeginOfTheSetup() {
        #expect(NexusEngine.inPlaceText("vendor/", workspace: "fix", afterBegin: .milliseconds(6240), took: .milliseconds(1730)) == "The clone of vendor/ of the workspace fix is in place, 6.2 s after the begin of its setup. The clone took 1.7 s.")
        #expect(NexusEngine.inPlaceText("node_modules/", workspace: "fix", afterBegin: nil, took: .milliseconds(20)) == "The clone of node_modules/ of the workspace fix is in place. The clone took 0.0 s.")
    }

    @Test func theLineAtTheEndOfAFreezeNamesItsSpareClones() {
        #expect(NexusEngine.freezeEndText("mysql-8.4", workspace: "fix", spares: 0) == "The freeze of mysql-8.4 for the workspace fix ended.")
        #expect(NexusEngine.freezeEndText("mysql-8.4", workspace: "fix", spares: 1) == "The freeze of mysql-8.4 for the workspace fix ended. It made 1 spare clone.")
        #expect(NexusEngine.freezeEndText("mariadb-11.4", workspace: "fix", spares: 3) == "The freeze of mariadb-11.4 for the workspace fix ended. It made 3 spare clones.")
    }

    @Test func eachNewWorkspaceWritesTheLineOfItsStart() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let logFile = root.appending(path: "activity.log")
        let engine = try await setupEngine(root: root, shop: shop, commands: [], activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two"], in: root, of: shop)
            try await settle(engine)

            let log = try String(contentsOf: logFile, encoding: .utf8)

            #expect(log.contains("The start of the setup of the workspace one took "))
            #expect(log.contains("The start of the setup of the workspace two took "))
            #expect(log.contains("after Nexus added the workspace."))
            #expect(log.contains("The clone of vendor/ of the workspace one is in place, "))
            #expect(log.contains("The clone of vendor/ of the workspace two is in place, "))
            #expect(await engine.setupStepTimes.isEmpty)
        }
    }

    @Test func theLineOfARestNamesItsSteps() {
        let begin = ContinuousClock.now
        let steps = [
            SetupStepTime(step: "the wait for mysql-8.4", began: begin, time: .milliseconds(2140)),
            SetupStepTime(step: "the commands of the site", began: begin + .seconds(3), time: .milliseconds(48_200)),
            SetupStepTime(step: "the wait for vendor/autoload.php", began: begin + .seconds(2), time: .milliseconds(10)),
        ]

        #expect(NexusEngine.restTimeText("fix", total: .milliseconds(51_700), steps: steps) == "The rest of the setup of the workspace fix took 51.7 s: the wait for mysql-8.4 2.1 s, the commands of the site 48.2 s.")
        #expect(NexusEngine.restTimeText("fix", total: .milliseconds(30), steps: []) == "The rest of the setup of the workspace fix took 0.0 s.")
    }

    @Test func eachSetupWritesTheLineOfItsRestWithItsSteps() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let logFile = root.appending(path: "activity.log")
        let engine = try await setupEngine(root: root, shop: shop, commands: ["sleep 0.3"], activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two"], in: root, of: shop)
            try await settle(engine)

            let lines = try String(contentsOf: logFile, encoding: .utf8).components(separatedBy: "\n")
            let rest = { (name: String) in lines.first { $0.contains("The rest of the setup of the workspace \(name) took ") } }

            #expect(rest("one")?.contains("the commands of the site 0.") == true)
            #expect(rest("two")?.contains("the commands of the site 0.") == true)
            #expect(await engine.setupStepTimes.isEmpty)
        }
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(2)))
    func realNewWorkspacesShareOneProbeOfTheMainCheckoutUntilItsConfigurationChanges() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await committedLaravelApplication(in: root, ignoring: ".env\nvendor\n")
        try write("APP_NAME=Shop\n", to: ".env", in: shop)
        var state = EngineState()
        state.sites = [Site(host: "shop.test", folder: shop, php: "8.5")]
        let engine = try makeSiteEngine(root: root, state: state)
        try await linkRealRuntimes(in: engine.paths)
        let main = RealPath.of(shop)

        try await whileRunning(engine) {
            try await settle(engine)
            try await addWorktrees(["one", "two"], in: root, of: shop)
            try await settle(engine)

            let first = try #require(await engine.shownConfigurations[main])
            let notIsolated = WorkspaceState.notIsolated("The connection main does not use a Nexus database instance.")

            #expect(await records(engine, of: shop).map(\.state) == [notIsolated, notIsolated])

            try write("APP_NAME=Shop\nAPP_DEBUG=true\n", to: ".env", in: shop)
            try await addWorktrees(["three"], in: root, of: shop)
            try await settle(engine)

            let second = try #require(await engine.shownConfigurations[main])

            #expect(second.files != first.files)
            #expect(await records(engine, of: shop).map(\.state) == [notIsolated, notIsolated, notIsolated])
        }
    }

    private func spareFolders(_ count: Int, of instance: String, in engine: NexusEngine) async throws -> [String] {
        var folders: [String] = []

        for _ in 0..<count {
            folders.append(await engine.spareCloneFolder(of: instance))
        }

        for folder in folders {
            try write("data", to: "ibdata1", in: URL(filePath: folder, directoryHint: .isDirectory))
        }

        return folders
    }

    private func pathExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private func spareRoot(of folder: String) -> String {
        (folder as NSString).deletingLastPathComponent
    }

    private func flushCount(_ client: DatabaseClient) async throws -> Int {
        let rows = try await client.rows("SHOW GLOBAL STATUS LIKE 'Com_flush'")

        return try #require(rows.first?.last.flatMap { Int($0) })
    }

    @Test func aStartMakesASpareForEachOtherNewWorkspaceOfItsSiteWithoutACloneOfTheInstance() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = { (instance: String, isComplete: Bool) in
            WorkspaceDatabaseServer(instance: instance, folder: "/clones/\(instance)/", port: 20000, account: .standard, isComplete: isComplete)
        }
        let workspace = { (name: String, state: WorkspaceState, servers: [WorkspaceDatabaseServer]) in
            Workspace(name: name, worktree: "/w/\(name)", folder: "/w/\(name)", state: state, servers: servers)
        }
        var state = EngineState()
        state.worktrees["/w"] = SiteWorktrees(workspaces: [
            workspace("start", .preparing, []),
            workspace("new", .preparing, []),
            workspace("begun", .preparing, [server("mysql-8.4", false)]),
            workspace("other-instance", .preparing, [server("mariadb-11.4", true)]),
            workspace("cloned", .preparing, [server("mysql-8.4", true)]),
            workspace("ready", .ready, []),
        ])
        state.worktrees["/many"] = SiteWorktrees(workspaces: (1...12).map { workspace("w\($0)", .preparing, []) })
        let engine = try makeSiteEngine(root: root, state: state)

        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/w", workspace: "start") == 3)
        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/other", workspace: "start") == 0)
        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/many", workspace: "w1") == NexusEngine.mostSpareClones)

        await engine.keepSpareClones(try await spareFolders(1, of: "mysql-8.4", in: engine), of: "mysql-8.4")
        await engine.keepSpareCloneOlderThanItsAge(try await spareFolders(1, of: "mysql-8.4", in: engine)[0], of: "mysql-8.4")

        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/w", workspace: "start") == 2)
        #expect(await engine.neededSpareClones(of: "mariadb-11.4", key: "/w", workspace: "start") == 3)
    }

    @Test func aFreezeMakesOneMoreSpareOnlyAfterANewWorkspaceOfItsSiteInTheLastMinute() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = { (name: String) in
            Workspace(name: name, worktree: "/w/\(name)", folder: "/w/\(name)", state: .preparing)
        }
        var state = EngineState()
        state.worktrees["/w"] = SiteWorktrees(workspaces: [workspace("start")])
        state.worktrees["/old"] = SiteWorktrees(workspaces: [workspace("changed")])
        let engine = try makeSiteEngine(root: root, state: state)

        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/w", workspace: "start") == 0)

        await engine.noteWorkspaceAddedBeforeTheRecentTime("changed", key: "/old")

        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/old", workspace: "changed") == 0)

        await engine.noteAddedWorkspaces(["/w": [workspace("start")]])

        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/w", workspace: "start") == 1)
        #expect(await engine.neededSpareClones(of: "mysql-8.4", key: "/old", workspace: "changed") == 0)
    }

    @Test func aFreezeAsksForASpareAgainForAWorkspaceThatNexusAddsDuringTheFreeze() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = { (name: String) in
            Workspace(name: name, worktree: "/w/\(name)", folder: "/w/\(name)", state: .preparing)
        }
        var state = EngineState()
        state.worktrees["/w"] = SiteWorktrees(workspaces: [workspace("start"), workspace("new")])
        let engine = try makeSiteEngine(root: root, state: state)

        let first = try #require(await engine.nextSpareCloneFolder(of: "mysql-8.4", key: "/w", workspace: "start", made: 0))

        #expect(await engine.nextSpareCloneFolder(of: "mysql-8.4", key: "/w", workspace: "start", made: 1) == nil)

        try await engine.stateStore.update { $0.worktrees["/w"]?.workspaces.append(workspace("later")) }

        let second = try #require(await engine.nextSpareCloneFolder(of: "mysql-8.4", key: "/w", workspace: "start", made: 1))

        #expect(second != first)
        #expect(await engine.nextSpareCloneFolder(of: "mysql-8.4", key: "/w", workspace: "start", made: 2) == nil)
    }

    @Test func aStartTakesAFreshSpareCloneAndAStartWithoutASpareGetsNone() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let data = await engine.paths.workspaceData
        let spare = try await spareFolders(1, of: "mysql-8.4", in: engine)[0]
        let target = data.appending(path: "one/mysql-8.4", directoryHint: .isDirectory).path(percentEncoded: false)
        let otherTarget = data.appending(path: "two/mysql-8.4", directoryHint: .isDirectory).path(percentEncoded: false)

        await engine.keepSpareClones([spare], of: "mysql-8.4")

        #expect(await engine.takeSpareClone(of: "mysql-8.4", to: target))
        #expect(try String(contentsOf: URL(filePath: target).appending(path: "ibdata1"), encoding: .utf8) == "data")
        #expect(!pathExists(spareRoot(of: spare)))
        #expect(await engine.spareCloneCounts.isEmpty)
        #expect(await !engine.takeSpareClone(of: "mysql-8.4", to: otherTarget))
        #expect(await !engine.takeSpareClone(of: "mariadb-11.4", to: otherTarget))
        #expect(!pathExists(otherTarget))
    }

    @Test func aSpareCloneOlderThanItsAgeGoesAndNoStartTakesIt() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let spare = try await spareFolders(1, of: "mysql-8.4", in: engine)[0]
        let target = await engine.paths.workspaceData.appending(path: "one/mysql-8.4", directoryHint: .isDirectory).path(percentEncoded: false)

        await engine.keepSpareCloneOlderThanItsAge(spare, of: "mysql-8.4")

        #expect(await !engine.takeSpareClone(of: "mysql-8.4", to: target))
        #expect(!pathExists(target))
        #expect(await engine.spareCloneCounts.isEmpty)
        #expect(await eventually { !pathExists(spareRoot(of: spare)) })
    }

    @Test func anUpdateOfAnInstanceRemovesItsSpareClonesAndKeepsTheSpareClonesOfOtherInstances() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let mysql = try await spareFolders(2, of: "mysql-8.4", in: engine)
        let mariadb = try await spareFolders(1, of: "mariadb-11.4", in: engine)

        await engine.keepSpareClones(mysql, of: "mysql-8.4")
        await engine.keepSpareClones(mariadb, of: "mariadb-11.4")
        await engine.discardSpareClones(of: "mysql-8.4")

        #expect(await engine.spareCloneCounts == ["mariadb-11.4": 1])
        #expect(await eventually { mysql.allSatisfy { !pathExists(spareRoot(of: $0)) } })
        #expect(pathExists(mariadb[0]))
    }

    @Test func theStartOfNexusdDeletesTheSpareClonesOfTheEarlierRun() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let spare = try await spareFolders(1, of: "mysql-8.4", in: engine)[0]
        let clone = await engine.paths.workspaceData.appending(path: "three/mysql-8.4", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)

        await engine.removeClonesOfEarlierRun()

        #expect(spareRoot(of: spare).hasSuffix(".noindex"))
        #expect(await eventually { !pathExists(spareRoot(of: spare)) })
        #expect(exists(clone))
    }

    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)))
    func realNewWorkspacesOfOneSiteTakeTheSpareClonesOfTheFirstFreeze() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await committedLaravelApplication(in: root, ignoring: ".env\nvendor\n")
        let port = freePortAboveNexus()
        try write("DB_PORT=\(port)\nDB_DATABASE=shop\n", to: ".env", in: shop)
        let logFile = root.appending(path: "activity.log")
        let engine = try await engineWithDatabase(root: root, shop: shop, runtime: ("mysql", "8.4"), port: port, activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await settle(engine)
            _ = try await engine.start("mysql-8.4")
            let client = try await databaseClient(engine, id: "mysql-8.4", port: port)
            try await client.query("CREATE DATABASE shop")
            let flushes = try await flushCount(client)

            try await addWorktrees(["one", "two", "three"], in: root, of: shop)
            try await settle(engine)

            let workspaces = await records(engine, of: shop)
            let log = try String(contentsOf: logFile, encoding: .utf8)

            #expect(workspaces.map(\.state) == [.ready, .ready, .ready])
            #expect(try await flushCount(client) == flushes + 1)
            #expect(log.contains("the freeze of mysql-8.4 with 3 spare clones"))
            #expect(log.contains("The freeze of mysql-8.4 for the workspace one ended. It made 3 spare clones."))
            #expect(await engine.spareCloneCounts == ["mysql-8.4": 1])

            for workspace in workspaces {
                let server = try #require(workspace.servers.first { $0.instance == "mysql-8.4" })

                #expect(spareRoot(of: server.folder).hasSuffix(".noindex"))
                #expect(try await databaseClient(engine, id: "mysql-8.4", port: server.port).exists("shop"))
            }
        }
    }

    // A write lock of another connection keeps the freeze in its wait. So the third worktree comes
    // while the freeze runs.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)))
    func realAWorkspaceThatNexusAddsDuringAFreezeTakesASpareCloneOfThatFreeze() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await committedLaravelApplication(in: root, ignoring: ".env\nvendor\n")
        let port = freePortAboveNexus()
        try write("DB_PORT=\(port)\nDB_DATABASE=shop\n", to: ".env", in: shop)
        let logFile = root.appending(path: "activity.log")
        let engine = try await engineWithDatabase(root: root, shop: shop, runtime: ("mysql", "8.4"), port: port, activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await settle(engine)
            _ = try await engine.start("mysql-8.4")
            let client = try await databaseClient(engine, id: "mysql-8.4", port: port)
            try await client.query("CREATE DATABASE shop; CREATE TABLE shop.items (id INT PRIMARY KEY)")
            let flushes = try await flushCount(client)
            let writer = try DatabaseSession(client)
            defer { writer.close() }

            try writer.send("LOCK TABLES shop.items WRITE;\nSELECT 'locked';")
            try #require(await writer.lines(until: "locked", within: .seconds(10)) != nil)

            try await addWorktrees(["one", "two"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            let freezeWaits = try await eventually {
                try await client.rows("SELECT COUNT(*) FROM performance_schema.processlist WHERE INFO LIKE 'FLUSH TABLES WITH READ LOCK%'").first?.first == "1"
            }

            try #require(freezeWaits)
            try await addWorktrees(["three"], in: root, of: shop)
            await engine.reconcileWorkspaces()
            try #require(await records(engine, of: shop).count == 3)
            try writer.send("UNLOCK TABLES;")
            try await settle(engine)

            let log = try String(contentsOf: logFile, encoding: .utf8)

            #expect(await records(engine, of: shop).map(\.state) == [.ready, .ready, .ready])
            #expect(try await flushCount(client) == flushes + 1)
            #expect(log.contains("the freeze of mysql-8.4 with 3 spare clones"))
            #expect(await engine.spareCloneCounts == ["mysql-8.4": 1])
        }
    }

    // A write lock of another connection keeps the freeze of the first workspace in its wait.
    @Test(.enabled(if: realRuntimes != nil), .timeLimit(.minutes(3)))
    func realAStartDoesNotWaitForTheFreezeOfAnotherAndARemovalInThatTimeMakesNoClone() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await committedLaravelApplication(in: root, ignoring: ".env\nvendor\n")
        let port = freePortAboveNexus()
        try write("DB_PORT=\(port)\nDB_DATABASE=shop\n", to: ".env", in: shop)
        let logFile = root.appending(path: "activity.log")
        let engine = try await engineWithDatabase(root: root, shop: shop, runtime: ("mysql", "8.4"), port: port, activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await settle(engine)
            _ = try await engine.start("mysql-8.4")
            let client = try await databaseClient(engine, id: "mysql-8.4", port: port)
            try await client.query("CREATE DATABASE shop; CREATE TABLE shop.items (id INT PRIMARY KEY)")
            let flushes = try await flushCount(client)
            let writer = try DatabaseSession(client)
            defer { writer.close() }

            try writer.send("LOCK TABLES shop.items WRITE;\nSELECT 'locked';")
            try #require(await writer.lines(until: "locked", within: .seconds(10)) != nil)

            try await addWorktrees(["one", "two"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            let bothStarted = await eventually { await engine.setupRests == 2 }

            try #require(bothStarted)
            #expect(try String(contentsOf: logFile, encoding: .utf8).contains("The freeze of mysql-8.4") == false)

            let kept = try #require(await records(engine, of: shop).first { $0.name == "one" })
            let removed = try #require(await records(engine, of: shop).first { $0.name == "two" })
            let removal = Task { await engine.handle(.removeWorkspace(host: "shop.test", name: "two", force: false)) }
            let removalWaits = await eventually { await engine.setupStops(in: removed.worktree) }

            try #require(removalWaits)
            try writer.send("UNLOCK TABLES;")

            #expect(await removal.value == .done(message: "The workspace two is removed."))
            try await settle(engine)

            let clones = try FileManager.default.contentsOfDirectory(atPath: await engine.paths.workspaceData.path(percentEncoded: false)).filter { !$0.hasPrefix("spare-") }

            #expect(await records(engine, of: shop).map(\.state) == [.ready])
            #expect(await records(engine, of: shop).map(\.name) == [kept.name])
            #expect(clones.count == 1)
            #expect(!FileManager.default.fileExists(atPath: removed.worktree))
            #expect(try await flushCount(client) == flushes + 1)
            #expect(await engine.spareCloneCounts == ["mysql-8.4": 2])
        }
    }

    @Test func theSetupsThatWaitForTheirRestKeepTheOrderOfIssue13() {
        let workspace = { (name: String, runState: WorkspaceRunState, awaitsSetup: Bool) in
            Workspace(name: name, worktree: "/w/\(name)", folder: "/w/\(name)", runState: runState, awaitsSetup: awaitsSetup)
        }
        let stopped = workspace("stopped", .stopped, false)
        let running = workspace("running", .running, false)
        let new = workspace("new", .running, true)
        let laterNew = workspace("later-new", .running, true)

        #expect(NexusEngine.firstWaitingSetup(in: [stopped, running, new, laterNew]) == 2)
        #expect(NexusEngine.firstWaitingSetup(in: [stopped, running]) == 1)
        #expect(NexusEngine.firstWaitingSetup(in: [stopped]) == 0)
        #expect(NexusEngine.firstWaitingSetup(in: []) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func twoChoicesOfAPortAtTheSameTimeGiveDifferentPorts() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await repository(in: root)
        let key = RealPath.of(shop)
        let workspaces = (1...6).map { Workspace(name: "w\($0)", worktree: "/w/w\($0)", folder: "/w/w\($0)") }
        var state = EngineState()
        state.sites = [Site(host: "shop.test", folder: shop, php: "8.4", automaticWorkspaces: false)]
        state.worktrees[key] = SiteWorktrees(workspaces: workspaces)
        let engine = try makeSiteEngine(root: root, state: state)

        let chosen = try await withThrowingTaskGroup(of: Workspace.self) { group in
            for workspace in workspaces {
                group.addTask { try await engine.assignNumbers(to: workspace, key: key, portTexts: ["{port:scout} {port:search}"]) }
            }

            return try await group.reduce(into: []) { $0.append($1) }
        }

        let ports = chosen.flatMap(\.ports.values)
        let recorded = await engine.stateStore.current().worktrees[key]?.workspaces.flatMap(\.ports.values) ?? []

        #expect(ports.count == 12)
        #expect(Set(ports).count == 12)
        #expect(Set(recorded) == Set(ports))
    }

    @Test func twoEnginesOfOneTestRunNeverChooseTheSamePortBeforeAServerListens() async throws {
        let roots = [shortTemporaryRoot(), shortTemporaryRoot()]
        defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        let engines = try roots.map { try makeSiteEngine(root: $0) }
        let names = ["scout", "search"]

        let first = await engines[0].freePorts(for: names, keeping: [:], from: NexusEngine.firstSharePort, in: EngineState())
        let second = await engines[1].freePorts(for: names, keeping: [:], from: NexusEngine.firstSharePort, in: EngineState())

        #expect(Set(first.values).isDisjoint(with: second.values))
        #expect(first.values.allSatisfy { $0 >= NexusEngine.firstSharePort })
    }

    @Test(.timeLimit(.minutes(1)))
    func oneInstallOfYarnRunsAtATimeAndASetupThatMustStopLeavesTheWait() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await repository(in: root)
        let engine = try makeSiteEngine(root: root)
        let worktree = RealPath.of(shop)
        let clock = ContinuousClock()

        #expect(await engine.takeYarnInstall(in: worktree))

        let start = clock.now
        let second = Task { await engine.takeYarnInstall(in: worktree) }
        let withoutGitFile = await engine.takeYarnInstall(in: root.appending(path: "gone").path(percentEncoded: false))

        try await Task.sleep(for: .milliseconds(500))
        #expect(await engine.yarnInstallRuns)
        await engine.endYarnInstall()

        #expect(await second.value)
        #expect(clock.now - start >= .milliseconds(500))
        #expect(!withoutGitFile)
        #expect(await engine.yarnInstallRuns)

        await engine.endYarnInstall()
        #expect(await engine.takeYarnInstall(in: worktree))
    }

    @Test(.timeLimit(.minutes(1)))
    func aRemovalStopsOnlyTheSetupOfItsWorktreeAlsoWhileThatSetupWaitsForItsRest() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let logFile = root.appending(path: "activity.log")
        let engine = try await setupEngine(root: root, shop: shop, commands: ["sleep 30"], limit: 1, activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            while await engine.setupWork != (commands: 1, waiting: 1) {
                try await Task.sleep(for: .milliseconds(5))
            }

            let inRest = try #require(await engine.runningCommands.keys.first)
            let waiting = try #require(await engine.waitingSetups.first?.workspace)
            let start = ContinuousClock.now
            let answer = await engine.handle(.removeWorkspace(host: "shop.test", name: waiting.name, force: false))

            #expect(answer == .done(message: "The workspace \(waiting.name) is removed."))
            #expect(ContinuousClock.now - start < .seconds(15))
            #expect(!FileManager.default.fileExists(atPath: waiting.worktree))
            #expect(await engine.runningCommands.keys.first == inRest)
            #expect(await engine.runningSetups.keys.sorted() == [inRest])

            let other = try #require(await records(engine, of: shop).first)
            let last = await engine.handle(.removeWorkspace(host: "shop.test", name: other.name, force: false))
            try await settle(engine)
            let log = try String(contentsOf: logFile, encoding: .utf8)

            #expect(last == .done(message: "The workspace \(other.name) is removed."))
            #expect(log.contains("The setup of the workspace \(waiting.name) stopped for a removal of its worktree."))
            #expect(log.contains("The setup of the workspace \(other.name) stopped for a removal of its worktree."))
            #expect(!log.contains("ended: Ready"))
            #expect(await records(engine, of: shop).isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aChangeOfTheSiteGivesEachOfItsSetupsThatRunANewSetup() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let logFile = root.appending(path: "activity.log")
        let engine = try await setupEngine(root: root, shop: shop, commands: ["sleep 0.5"], activity: ActivityLog(file: logFile, source: "nexusd"))

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            while await engine.runningCommands.count < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }

            try await engine.setUpWorkspacesAgain(keys: [RealPath.of(shop)])
            try await settle(engine)
            let log = try String(contentsOf: logFile, encoding: .utf8)

            #expect(log.contains("The settings of the site changed during the setup of the workspace one. Nexus sets it up again."))
            #expect(log.contains("The settings of the site changed during the setup of the workspace two. Nexus sets it up again."))
            #expect(log.contains("The setup of the workspace one ended: Ready."))
            #expect(log.contains("The setup of the workspace two ended: Ready."))
            #expect(await records(engine, of: shop).map(\.state) == [.ready, .ready])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSetupThatNobodyWaitsForStartsOnlyWhenAPlaceForItsRestIsFree() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let names = ["one", "two", "three"]
        let engine = try await setupEngine(root: root, shop: shop, commands: [], limit: 1, quiet: .milliseconds(600))

        try await whileRunning(engine) {
            try await addWorktrees(names, in: root, of: shop)
            try await settle(engine)

            #expect(await records(engine, of: shop).map(\.awaitsSetup) == [false, false, false])

            // A write of another program in vendor makes the rest of each setup wait for the quiet
            // time. So the setups cannot end before the next one could start.
            for name in names {
                try write("{}", to: "vendor/new/installed.json", in: root.appending(path: name))
            }

            try await engine.setUpWorkspacesAgain(keys: [RealPath.of(shop)])

            let highest = try await highestNumbers(of: engine) { await !engine.workspaceWorkRuns }

            #expect(highest.setups == 1)
            #expect(highest.rests == 1)
            #expect(await records(engine, of: shop).map(\.state) == [.ready, .ready, .ready])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aStopOfNexusdEndsEachCommandAndLeavesNoSetupInTheWait() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let engine = try await setupEngine(root: root, shop: shop, commands: ["sleep 30"], limit: 2)

        try await whileRunning(engine) {
            try await addWorktrees(["one", "two", "three"], in: root, of: shop)
            await engine.reconcileWorkspaces()

            while await engine.setupWork != (commands: 2, waiting: 1) {
                try await Task.sleep(for: .milliseconds(5))
            }

            let start = ContinuousClock.now
            await engine.stopWatchingWorktrees()

            while await engine.workspaceWorkRuns {
                try await Task.sleep(for: .milliseconds(10))
            }

            #expect(ContinuousClock.now - start < .seconds(15))
            #expect(await engine.runningSetups.isEmpty)
            #expect(await engine.waitingSetups.isEmpty)
            #expect(await engine.runningCommands.isEmpty)
            #expect(await records(engine, of: shop).map(\.state) == [.preparing, .preparing, .preparing])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aSetupWithACloneOfNexusDoesNotWaitForTheQuietTime() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let engine = try await setupEngine(root: root, shop: shop, commands: [], quiet: .seconds(6))

        try await whileRunning(engine) {
            let start = ContinuousClock.now

            try await addWorktrees(["one"], in: root, of: shop)
            try await settle(engine)

            #expect(ContinuousClock.now - start < .seconds(4))
            #expect(exists(root.appending(path: "one/vendor/autoload.php")))
            #expect(await records(engine, of: shop).map(\.state) == [.ready])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aWriteOfAnotherProgramAfterTheCloneStillGivesTheWait() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await siteWithVendor(in: root)
        let engine = try await setupEngine(root: root, shop: shop, commands: [], quiet: .seconds(2))

        try await whileRunning(engine) {
            try await addWorktrees(["one"], in: root, of: shop)
            try await settle(engine)
            try write("{}", to: "vendor/new/installed.json", in: root.appending(path: "one"))

            let start = ContinuousClock.now

            _ = await engine.handle(.retryWorkspace(host: "shop.test", name: "one"))
            try await settle(engine)

            #expect(ContinuousClock.now - start >= .seconds(1))
            #expect(await records(engine, of: shop).map(\.state) == [.ready])
        }
    }
}
