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
