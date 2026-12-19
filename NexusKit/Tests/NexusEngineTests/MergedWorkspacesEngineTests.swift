import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor
import NexusWorkspaces
import Testing
@testable import NexusEngine

// The removal of merged workspaces (issue #23). Each test has its own git repository in /tmp.
extension NexusEngineTests {
    private static let hour: TimeInterval = 3600
    private static let mergedDay: TimeInterval = 86_400

    private func mergedShop(in root: URL) async throws -> (shop: URL, engine: NexusEngine) {
        let shop = root.appending(path: "shop", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shop, withIntermediateDirectories: true)
        try Data("shop\n".utf8).write(to: shop.appending(path: "readme.txt"))
        try await git("init", "-q", "-b", "main", in: shop)
        try await git("add", "readme.txt", in: shop)
        try await git("commit", "-q", "-m", "first", in: shop)

        var state = EngineState()
        state.sites = [Site(host: "shop.test", folder: shop, php: "8.4")]
        let engine = try makeSiteEngine(root: root, state: state)
        try await settle(engine)
        return (shop, engine)
    }

    // A worktree with a branch of the same name. commits makes one commit with a file of that name.
    @discardableResult
    private func mergedWorktree(_ name: String, of shop: URL, in root: URL, commits: Bool = true) async throws -> URL {
        try await mergedWorktree(name, of: shop, at: root.appending(path: name, directoryHint: .isDirectory), commits: commits)
    }

    @discardableResult
    private func mergedWorktree(_ name: String, of shop: URL, at worktree: URL, commits: Bool = true) async throws -> URL {
        try await git("worktree", "add", "-q", "-b", name, worktree.path(percentEncoded: false), in: shop)

        if commits {
            try Data("\(name)\n".utf8).write(to: worktree.appending(path: "\(name).txt"))
            try await git("add", "-A", in: worktree)
            try await git("commit", "-q", "-m", name, in: worktree)
        }

        return worktree
    }

    private func verdicts(_ engine: NexusEngine, after: MergedWorkspaceRemoval? = nil, now: Date = .now) async throws -> [String: MergedWorkspace] {
        let list = try await engine.mergedWorkspaces(host: "shop.test", after: after, now: now)

        return Dictionary(list.workspaces.map { ($0.name, $0) }) { first, _ in first }
    }

    private func names(_ engine: NexusEngine) async -> [String] {
        guard case .sites(let sites) = await engine.handle(.sites) else {
            return []
        }

        return sites.flatMap { $0.workspaces ?? [] }.map(\.name).sorted()
    }

    @Test func aMergedBranchGoesAndABranchWithOpenWorkStays() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await mergedWorktree("squashed", of: shop, in: root)
        try await mergedWorktree("open", of: shop, in: root)
        try await mergedWorktree("fresh", of: shop, in: root, commits: false)
        let dirty = try await mergedWorktree("dirty", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await git("merge", "-q", "--no-edit", "dirty", in: shop)
        try await git("merge", "-q", "--squash", "squashed", in: shop)
        try await git("commit", "-q", "-m", "squashed", in: shop)
        try Data("note\n".utf8).write(to: dirty.appending(path: "note.txt"))
        try await settle(engine)

        let found = try await verdicts(engine)

        #expect(found["done"] == MergedWorkspace(host: "shop.test", name: "done", goes: true, reason: "The branch done is merged into main."))
        #expect(found["squashed"] == MergedWorkspace(host: "shop.test", name: "squashed", goes: true, reason: "The branch squashed is merged into main."))
        #expect(found["open"] == MergedWorkspace(host: "shop.test", name: "open", goes: false, reason: "The branch open is not merged into main."))
        #expect(found["fresh"] == MergedWorkspace(host: "shop.test", name: "fresh", goes: false, reason: "The branch fresh has no commits yet. Nexus removes such a workspace after 5 days without activity."))
        #expect(found["dirty"] == MergedWorkspace(host: "shop.test", name: "dirty", goes: false, reason: "1 change is not committed."))
    }

    @Test func aWorkspaceWithoutCommitsGoesOnlyWhenItIsOld() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("fresh", of: shop, in: root, commits: false)
        try await settle(engine)

        let soon = try await verdicts(engine, after: .atOnce)
        let later = try await verdicts(engine, after: .atOnce, now: Date.now.addingTimeInterval(6 * Self.mergedDay))

        #expect(soon["fresh"]?.goes == false)
        #expect(later["fresh"] == MergedWorkspace(host: "shop.test", name: "fresh", goes: true, reason: "The branch fresh has no commits. The workspace has no activity for 5 days."))
    }

    @Test func aWorkspaceWithoutCommitsKeepsWorkThatIsNotCommitted() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        let fresh = try await mergedWorktree("fresh", of: shop, in: root, commits: false)
        try Data("draft\n".utf8).write(to: fresh.appending(path: "draft.txt"))
        try await settle(engine)

        let soon = try await verdicts(engine, after: .atOnce)
        let later = try await verdicts(engine, after: .atOnce, now: Date.now.addingTimeInterval(6 * Self.mergedDay))

        #expect(soon["fresh"]?.reason == "The branch fresh has no commits yet. Nexus removes such a workspace after 5 days without activity.")
        #expect(later["fresh"] == MergedWorkspace(host: "shop.test", name: "fresh", goes: false, reason: "1 change is not committed."))
    }

    @Test func aChoiceWithATimeWaitsForThatTimeWithoutActivity() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)

        let never = try await verdicts(engine, after: .never)
        let atOnce = try await verdicts(engine, after: .atOnce)
        let early = try await verdicts(engine, after: .oneDay, now: Date.now.addingTimeInterval(2 * Self.hour + 60))
        let late = try await verdicts(engine, after: .oneDay, now: Date.now.addingTimeInterval(Self.mergedDay + 60))

        #expect(never["done"]?.goes == false)
        #expect(never["done"]?.reason == MergedWorkspaces.neverText)
        #expect(atOnce["done"]?.goes == true)
        #expect(early["done"] == MergedWorkspace(host: "shop.test", name: "done", goes: false, reason: "Its last activity was 2 hours ago."))
        #expect(late["done"]?.goes == true)
    }

    @Test func aChoiceWithATimeWaitsOneHourAfterTheStartOfNexusd() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)
        let now = Date.now.addingTimeInterval(2 * Self.mergedDay)
        await engine.useActivityBaseline(now.addingTimeInterval(-600))

        let afterStart = try await engine.mergedVerdicts(host: "shop.test", after: .oneDay, now: now).map(\.row)
        let atOnce = try await engine.mergedVerdicts(host: "shop.test", after: .atOnce, now: now).map(\.row)

        #expect(afterStart == [MergedWorkspace(host: "shop.test", name: "done", goes: false, reason: MergedWorkspaceReason.afterStart)])
        #expect(atOnce.map(\.goes) == [true])
    }

    @Test func theListForANewChoiceAndItsConfirmedCheckDoNotWaitAfterTheStartOfNexusd() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)
        let now = Date.now.addingTimeInterval(2 * Self.mergedDay)
        await engine.useActivityBaseline(now.addingTimeInterval(-600))
        try await engine.stateStore.update { $0.workspaceSettings.removeMergedAfter = .oneDay }

        let shown = try await verdicts(engine, after: .oneDay, now: now)

        #expect(shown["done"] == MergedWorkspace(host: "shop.test", name: "done", goes: true, reason: "The branch done is merged into main."))

        await engine.checkMergedWorkspaces(now: now)

        #expect(await names(engine) == ["done"])

        await engine.checkMergedWorkspaces(now: now, confirmed: true)

        #expect(await names(engine).isEmpty)
    }

    @Test func aLockAWorkspaceThatStaysAwakeAndADetachedHeadStay() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        let locked = try await mergedWorktree("locked", of: shop, in: root)
        try await mergedWorktree("awake", of: shop, in: root)
        let detached = try await mergedWorktree("detached", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "locked", in: shop)
        try await git("merge", "-q", "--no-edit", "awake", in: shop)
        try await git("merge", "-q", "--no-edit", "detached", in: shop)
        try await git("worktree", "lock", "--reason", "a long test", locked.path(percentEncoded: false), in: shop)
        try await git("checkout", "-q", "--detach", in: detached)
        try await settle(engine)
        _ = await engine.handle(.setKeepAwake(host: "shop.test", name: "awake", keepAwake: true))

        let found = try await verdicts(engine)

        #expect(found["locked"] == MergedWorkspace(host: "shop.test", name: "locked", goes: false, reason: "git locked this worktree with the reason \"a long test\". Remove the lock with git worktree unlock."))
        #expect(found["awake"] == MergedWorkspace(host: "shop.test", name: "awake", goes: false, reason: "\"Stop when idle\" is off for this workspace."))
        #expect(found["detached"] == MergedWorkspace(host: "shop.test", name: "detached", goes: false, reason: "Its worktree is on no branch."))
    }

    @Test func aMainCheckoutWithoutABranchKeepsEachWorkspace() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await git("checkout", "-q", "--detach", in: shop)
        try await settle(engine)

        #expect(try await verdicts(engine)["done"] == MergedWorkspace(host: "shop.test", name: "done", goes: false, reason: "The main checkout is on no branch."))
    }

    @Test func aMergeOnTheRemoteCountsAfterGitFetch() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)
        let origin = root.appending(path: "origin.git", directoryHint: .isDirectory)
        let other = root.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try await git("init", "-q", "--bare", "-b", "main", in: origin)
        try await git("remote", "add", "origin", origin.path(percentEncoded: false), in: shop)
        try await git("push", "-q", "-u", "origin", "main", in: shop)

        let worktree = try await mergedWorktree("done", of: shop, in: root)
        try await git("push", "-q", "-u", "origin", "done", in: worktree)
        try await git("clone", "-q", origin.path(percentEncoded: false), other.path(percentEncoded: false), in: root)
        try await git("merge", "-q", "--squash", "origin/done", in: other)
        try await git("commit", "-q", "-m", "done (#1)", in: other)
        try await git("push", "-q", "origin", "main", in: other)
        try await settle(engine)

        let before = try await verdicts(engine)
        try await git("fetch", "-q", in: shop)
        let after = try await verdicts(engine)

        #expect(before["done"]?.goes == false)
        #expect(after["done"] == MergedWorkspace(host: "shop.test", name: "done", goes: true, reason: "The branch done is merged into main."))
    }

    @Test func aFolderThatIsGoneCountsOnlyWhileTheFolderAboveItExists() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)
        let folder = root.appending(path: "disk", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let deleted = try await mergedWorktree("deleted", of: shop, in: root)
        try await mergedWorktree("away", of: shop, at: folder.appending(path: "away", directoryHint: .isDirectory))
        try await git("merge", "-q", "--no-edit", "deleted", in: shop)
        try await git("merge", "-q", "--no-edit", "away", in: shop)
        try await settle(engine)
        try FileManager.default.removeItem(at: deleted)
        try FileManager.default.removeItem(at: folder)
        try await settle(engine)

        let found = try await verdicts(engine)

        #expect(found["deleted"] == MergedWorkspace(host: "shop.test", name: "deleted", goes: true, reason: "The branch deleted is merged into main. Its folder is gone."))
        #expect(found["away"] == MergedWorkspace(host: "shop.test", name: "away", goes: false, reason: "Its folder and the folder above it are gone. Their disk can come back."))

        _ = await engine.handle(.removeMergedWorkspaces(host: "shop.test"))

        #expect(await names(engine) == ["away"])
    }

    @Test func aRemovalByItselfWritesItsReasonToTheActivityLog() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shop = try await repository(in: root)
        let logFile = root.appending(path: "activity.log")
        let activity = ActivityLog(file: logFile, source: "nexusd")
        var state = EngineState()
        state.sites = [Site(host: "shop.test", folder: shop, php: "8.4")]
        state.workspaceSettings.removeMergedAfter = .atOnce
        let engine = try makeSiteEngine(root: root, state: state, activity: activity)

        try await settle(engine)
        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)
        await engine.checkMergedWorkspaces()
        activity.waitForWrites()

        let lines = try String(contentsOf: logFile, encoding: .utf8).split(separator: "\n").map(String.init)

        #expect(lines.contains { $0.hasSuffix("nexusd workspace: Nexus removes the workspace done by itself. The branch done is merged into main.") })
        #expect(await names(engine).isEmpty)
    }

    @Test func theCheckRemovesAMergedWorkspaceAndTheAppGetsOneNotice() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        let done = try await mergedWorktree("done", of: shop, in: root)
        try await mergedWorktree("open", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)

        await engine.checkMergedWorkspaces()

        #expect(await names(engine) == ["done", "open"])

        try await engine.stateStore.update { $0.workspaceSettings.removeMergedAfter = .atOnce }
        await engine.checkMergedWorkspaces()

        #expect(await names(engine) == ["open"])
        #expect(!FileManager.default.fileExists(atPath: done.path(percentEncoded: false)))
        #expect(await engine.handle(.mergedWorkspaceNotices) == .mergedWorkspaceNotices([MergedWorkspacesNotice(host: "shop.test", names: ["done"])]))
        #expect(await engine.handle(.mergedWorkspaceNotices) == .mergedWorkspaceNotices([]))

        try await git("rev-parse", "--verify", "--quiet", "refs/heads/done", in: shop)
    }

    @Test func aNewChoiceOfTheSettingStartsTheCheckAtOnce() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)

        var settings = await engine.stateStore.current().workspaceSettings
        settings.removeMergedAfter = .atOnce
        #expect(await engine.handle(.setWorkspaceSettings(settings)) == .done(message: "The settings of the workspaces are changed."))

        #expect(await eventually { await names(engine).isEmpty })
    }

    @Test func theCommandRemovesTheMergedWorkspacesWithoutANotice() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("done", of: shop, in: root)
        try await mergedWorktree("open", of: shop, in: root)
        try await git("merge", "-q", "--no-edit", "done", in: shop)
        try await settle(engine)

        guard case .mergedWorkspaces(let preview) = await engine.handle(.mergedWorkspaces(host: "shop.test")) else {
            Issue.record("No list of the merged workspaces")
            return
        }

        guard case .mergedWorkspaces(let removed) = await engine.handle(.removeMergedWorkspaces(host: "shop.test")) else {
            Issue.record("No answer of the removal")
            return
        }

        #expect(preview.going.map(\.name) == ["done"])
        #expect(preview.dumpDays == 7)
        #expect(await names(engine) == ["open"])
        #expect(removed.workspaces == [
            MergedWorkspace(host: "shop.test", name: "done", goes: true, reason: "The branch done is merged into main."),
            MergedWorkspace(host: "shop.test", name: "open", goes: false, reason: "The branch open is not merged into main."),
        ])
        #expect(await engine.handle(.mergedWorkspaceNotices) == .mergedWorkspaceNotices([]))
        #expect(await engine.handle(.mergedWorkspaces(host: "nope.test")) == .failure(message: "Nexus has no site nope.test."))
    }

    @Test func theOldWorkspacesShowASquashMergeAsMerged() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("squashed", of: shop, in: root)
        try await mergedWorktree("open", of: shop, in: root)
        try await git("merge", "-q", "--squash", "squashed", in: shop)
        try await git("commit", "-q", "-m", "squashed", in: shop)
        try await settle(engine)

        let list = try await engine.oldWorkspaces(host: "shop.test", days: nil, now: Date.now.addingTimeInterval(6 * Self.mergedDay))
        let merged = Dictionary(list.workspaces.map { ($0.name, $0.merged) }) { first, _ in first }

        #expect(merged == ["squashed": true, "open": false])
        #expect(list.mainBranch == "main")
        #expect(list.showsMergedLine)
    }

    @Test func theMergeCheckAsksGitOneTimeForEachPairOfCommits() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (shop, engine) = try await mergedShop(in: root)

        try await mergedWorktree("open", of: shop, in: root)
        try await settle(engine)
        let git = try #require(await GitTool.executable())

        let first = try await engine.mergeCheck(repository: RealPath.of(shop), git: git).isMerged("open")
        await engine.remember(first?.asked.map { (key: $0, merged: false) })
        let second = try await engine.mergeCheck(repository: RealPath.of(shop), git: git).isMerged("open")

        try Data("more\n".utf8).write(to: shop.appending(path: "more.txt"))
        try await self.git("add", "-A", in: shop)
        try await self.git("commit", "-q", "-m", "more", in: shop)
        let third = try await engine.mergeCheck(repository: RealPath.of(shop), git: git).isMerged("open")

        #expect(first?.merged == false)
        #expect(first?.asked != nil)
        #expect(second?.merged == false)
        #expect(second?.asked == nil)
        #expect(third?.asked != nil)
        #expect(third?.asked != first?.asked)
    }
}
