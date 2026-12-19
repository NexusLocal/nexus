import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusWorkspaces

// What git knows for the merge check of one repository (owner, 2026-12-18, issue #23). targets
// holds the commit of the upstream of the main branch and the commit of the main branch itself.
// The upstream is mostly newer, because a merge on the remote comes with git fetch. worktrees is
// nil when git cannot list them. known holds the answers of earlier checks.
struct MergeCheck: Sendable {
    let repository: String
    let git: URL
    let mainBranch: String?
    let targets: [String]
    let branches: [String: String]
    let worktrees: [Worktree]?
    let known: [String: Bool]

    // nil for a branch that git does not know. asked is the key of an answer that git gave now.
    func isMerged(_ branch: String) async throws -> (merged: Bool, asked: String?)? {
        guard let commit = branches[branch] else {
            return nil
        }

        let key = ([repository, commit] + targets).joined(separator: "\n")

        if let answer = known[key] {
            return (answer, nil)
        }

        for target in targets where try await GitTool.mergeChangesNothing(commit, into: target, repository: repository, git: git) {
            return (true, key)
        }

        return (false, key)
    }
}

// The rule for one workspace. key is the key of its record, and host is the first host of the
// first site of its project.
struct MergedVerdict: Sendable {
    let key: String
    let host: String
    let workspace: Workspace
    var goes: Bool
    var reason: String
    var refused = false

    var row: MergedWorkspace {
        MergedWorkspace(host: host, name: workspace.name, goes: goes, reason: reason, hasDatabases: !workspace.databases.isEmpty, refused: refused)
    }
}

// Merged workspaces (owner, 2026-12-18, issue #23). Nexus removes a workspace by itself only when
// "Remove" of Settings > Workspaces has a time and each check of the rule passes. The checks that
// need the state of nexusd come first. The checks of git run next to the engine, because git
// status and a merge check can take a second for each worktree. The removal is the removal of the
// app. It never sends --force. The branch stays.
extension NexusEngine {
    private static let mergeChecksAtOnce = 4
    private static let mostMergeResults = 2000

    struct MergedQuestion: Sendable {
        let workspace: Workspace
        let isOld: Bool
    }

    struct MergedAnswer: Sendable {
        let goes: Bool
        let reason: String
        let asked: (key: String, merged: Bool)?
    }

    func startMergedChecks() {
        guard mergedCheck == nil else {
            return
        }

        mergedCheck = Task { [weak self, wait = mergedCheckWait] in
            while (try? await Task.sleep(for: wait)) != nil, let engine = self {
                await engine.checkMergedWorkspaces()
            }
        }
    }

    // A removal needs the database servers for the dumps. So this check waits while the services
    // are stopped. It also waits for the restart of nexusd after an update of the app. A test gives
    // another now. confirmed is the check after a new choice of "Remove". The app showed the
    // workspaces that go, and the user said yes. So that check does not wait after a start of nexusd.
    func checkMergedWorkspaces(now: Date = .now, confirmed: Bool = false) async {
        guard !checkingMergedWorkspaces, !watchingStopped, updateBuild == nil else {
            return
        }

        let setting = await stateStore.current().workspaceSettings.removeMergedAfter

        guard setting != .never, await !servicesAreStopped() else {
            return
        }

        checkingMergedWorkspaces = true
        defer { checkingMergedWorkspaces = false }

        guard let verdicts = try? await mergedVerdicts(host: nil, after: setting, now: now, waitsAfterStart: !confirmed) else {
            return
        }

        _ = await remove(verdicts, byItself: true)
    }

    // The app asks for this list before a new choice of "Remove", and the user confirms the
    // workspaces that go. A user mostly makes that choice soon after an update, so soon after a
    // start of nexusd. With the wait after a start, this list would be empty then. The check of
    // one hour later would remove workspaces that the user never saw. So this list does not wait.
    func mergedWorkspaces(host: String?, after: MergedWorkspaceRemoval?, now: Date = .now) async throws -> MergedWorkspaceList {
        let verdicts = try await mergedVerdicts(host: host, after: after, now: now, waitsAfterStart: false)

        return MergedWorkspaceList(workspaces: verdicts.map(\.row), dumpDays: await stateStore.current().workspaceSettings.keptDumpDays)
    }

    // nexus workspace remove --merged. Someone asked for this removal. So it does not wait for a time
    // without activity. It also gives no notification.
    func removeMergedWorkspaces(host: String?, now: Date = .now) async throws -> MergedWorkspaceList {
        let verdicts = try await mergedVerdicts(host: host, after: nil, now: now)
        let removal = await remove(verdicts, byItself: false)

        return MergedWorkspaceList(workspaces: removal.verdicts.map(\.row), warnings: removal.warnings, dumpDays: await stateStore.current().workspaceSettings.keptDumpDays)
    }

    // The app asks while another app is active, as for the old workspaces. nexusd names each
    // removal one time.
    func dueMergedWorkspaceNotices() async throws -> [MergedWorkspacesNotice] {
        let state = await stateStore.current()

        guard !state.mergedRemovalNotices.isEmpty else {
            return []
        }

        let hosts = Dictionary(resolvedSites(state).map { (ProjectFolder.workspaceKey(of: $0.site), $0.site.host) }) { first, _ in first }
        let notices = state.mergedRemovalNotices.sorted { $0.key < $1.key }.compactMap { key, names in
            hosts[key].map { MergedWorkspacesNotice(host: $0, names: names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }) }
        }

        try await stateStore.update { $0.mergedRemovalNotices = [:] }
        return notices
    }

    // The rule for each workspace of one site, or of each site without a host. after nil does not
    // wait for a time without activity. The answer has the order of the sites and of their records.
    func mergedVerdicts(host: String?, after: MergedWorkspaceRemoval?, now: Date = .now, waitsAfterStart: Bool = true) async throws -> [MergedVerdict] {
        let state = await stateStore.current()
        let resolved = resolvedSites(state).map(\.site)
        var projects = Dictionary(grouping: resolved, by: ProjectFolder.workspaceKey(of:))

        if let host {
            guard let site = resolved.first(where: { $0.hosts.contains(host) }) else {
                throw RuntimeError.unsupported("Nexus has no site \(host).")
            }

            let key = ProjectFolder.workspaceKey(of: site)
            projects = projects.filter { $0.key == key }
        }

        let settings = state.workspaceSettings
        let linked = ownersWithLinks(state, sites: resolved)
        var git: URL?
        var verdicts: [MergedVerdict] = []

        for (key, sites) in projects.sorted(by: { $0.value[0].host.localizedStandardCompare($1.value[0].host) == .orderedAscending }) {
            let tracked = trackedWorkspaces(key: key, sites: sites, state: state)

            guard !tracked.isEmpty, let repository = tracked[0].repository else {
                continue
            }

            var found: [String: (goes: Bool, reason: String)] = [:]
            var questions: [MergedQuestion] = []

            for item in tracked {
                let last = [lastActivity(of: item)?.date, lastStarts[item.owner]].compactMap { $0 }.max()

                if let reason = stayReason(of: item, last: last, after: after, linked: linked, now: now, waitsAfterStart: waitsAfterStart) {
                    found[item.workspace.name] = (false, reason)
                } else {
                    questions.append(MergedQuestion(workspace: item.workspace, isOld: OldWorkspaces.isOld(last, days: settings.oldAfterDays, now: now)))
                }
            }

            if !questions.isEmpty {
                if git == nil {
                    git = await GitTool.executable()
                }

                guard let git else {
                    throw RuntimeError.unsupported(GitTool.missing)
                }

                let check = await mergeCheck(repository: repository, git: git)
                let answers = await Self.gitAnswers(to: questions, check: check, oldAfterDays: settings.oldAfterDays)

                for (question, answer) in zip(questions, answers) {
                    found[question.workspace.name] = (answer.goes, answer.reason)
                    remember(answer.asked)
                }
            }

            verdicts += tracked.compactMap { item in
                found[item.workspace.name].map { MergedVerdict(key: key, host: sites[0].host, workspace: item.workspace, goes: $0.goes, reason: $0.reason) }
            }
        }

        return verdicts
    }

    // The checks that need no run of git. A workspace whose folder is gone gets no setup. So its
    // state Preparing does not keep it.
    private func stayReason(of tracked: TrackedWorkspace, last: Date?, after: MergedWorkspaceRemoval?, linked: Set<String>, now: Date, waitsAfterStart: Bool) -> String? {
        let workspace = tracked.workspace

        guard after != .never else {
            return MergedWorkspaces.neverText
        }

        if workspace.state == .preparing, FileManager.default.fileExists(atPath: workspace.worktree) {
            return MergedWorkspaceReason.setsUp
        }

        if workspace.keepAwake {
            return MergedWorkspaceReason.keptAwake
        }

        if linked.contains(tracked.owner) {
            return MergedWorkspaceReason.hasLink
        }

        if workspaceStarts[tracked.owner] != nil || nexusWorks(in: workspace, owner: tracked.owner) {
            return MergedWorkspaceReason.inUse
        }

        guard let wait = after?.wait, wait > 0 else {
            return nil
        }

        guard let last else {
            return MergedWorkspaceReason.noActivity
        }

        guard now.timeIntervalSince(last) >= wait else {
            return MergedWorkspaceReason.activity(last, now: now)
        }

        guard waitsAfterStart else {
            return nil
        }

        return now.timeIntervalSince(activityBaseline) >= min(wait, MergedWorkspaces.waitAfterStart) ? nil : MergedWorkspaceReason.afterStart
    }

    func mergeCheck(repository: String, git: URL) async -> MergeCheck {
        async let currentBranch = GitTool.currentBranch(repository: repository, git: git)
        async let branchCommits = try? GitTool.branchCommits(repository: repository, git: git)
        async let listed = try? WorktreeList.read(repository: repository, git: git)

        let mainBranch = await currentBranch
        let branches = await branchCommits ?? [:]
        var targets: [String] = []

        if let mainBranch {
            if let upstream = await GitTool.upstreamCommit(of: mainBranch, repository: repository, git: git) {
                targets.append(upstream)
            }

            if let own = branches[mainBranch], !targets.contains(own) {
                targets.append(own)
            }
        }

        return MergeCheck(repository: repository, git: git, mainBranch: mainBranch, targets: targets, branches: branches, worktrees: await listed, known: mergeResults)
    }

    func remember(_ asked: (key: String, merged: Bool)?) {
        guard let asked else {
            return
        }

        if mergeResults.count >= Self.mostMergeResults {
            mergeResults = [:]
        }

        mergeResults[asked.key] = asked.merged
    }

    // git status runs in each worktree, and a project can have 60 workspaces.
    private static func gitAnswers(to questions: [MergedQuestion], check: MergeCheck, oldAfterDays: Int) async -> [MergedAnswer] {
        await withTaskGroup(of: (index: Int, answer: MergedAnswer).self) { group in
            var answers: [(index: Int, answer: MergedAnswer)] = []

            for (index, question) in questions.enumerated() {
                if index >= mergeChecksAtOnce, let done = await group.next() {
                    answers.append(done)
                }

                group.addTask { (index, await gitAnswer(to: question, check: check, oldAfterDays: oldAfterDays)) }
            }

            for await done in group {
                answers.append(done)
            }

            return answers.sorted { $0.index < $1.index }.map(\.answer)
        }
    }

    // A folder that is gone has no changes to keep. Its disk can be away. So the folder above it
    // must be there (owner, 2026-12-18). A branch without commits of its own is merged too. Such a
    // workspace is new, or nobody used it. So it goes only when it is also old.
    static func gitAnswer(to question: MergedQuestion, check: MergeCheck, oldAfterDays: Int) async -> MergedAnswer {
        let worktree = question.workspace.worktree
        let stays = { (reason: String) in MergedAnswer(goes: false, reason: reason, asked: nil) }

        guard let main = check.mainBranch, !check.targets.isEmpty else {
            return stays(MergedWorkspaceReason.noMainBranch)
        }

        guard let listed = check.worktrees?.first(where: { $0.path == worktree }) else {
            return stays(MergedWorkspaceReason.notListed)
        }

        guard let branch = listed.branch else {
            return stays(MergedWorkspaceReason.noBranch)
        }

        if let lock = listed.locked {
            return stays(WorkspaceRemovalText.lockedHelp(reason: lock))
        }

        let folderGone = listed.prunable || !FileManager.default.fileExists(atPath: worktree)

        guard !folderGone || FileManager.default.fileExists(atPath: (worktree as NSString).deletingLastPathComponent) else {
            return stays(MergedWorkspaceReason.folderAndParentGone)
        }

        let merge: (merged: Bool, asked: String?)

        do {
            guard let answer = try await check.isMerged(branch) else {
                return stays(MergedWorkspaceReason.notListed)
            }

            merge = answer
        } catch {
            return stays(MergedWorkspaceReason.mergeProblem(ErrorText.plain(error)))
        }

        let asked = merge.asked.map { (key: $0, merged: merge.merged) }

        guard merge.merged else {
            return MergedAnswer(goes: false, reason: MergedWorkspaceReason.notMerged(branch: branch, main: main), asked: asked)
        }

        let hasCommits = await GitTool.hasOwnCommits(branch: branch, repository: check.repository, git: check.git)

        guard hasCommits || question.isOld else {
            return MergedAnswer(goes: false, reason: MergedWorkspaceReason.noCommits(branch: branch, days: oldAfterDays), asked: asked)
        }

        // The merge check has its answer from an earlier check most of the time. git status reads
        // each file of a worktree. So it runs only for a workspace that can go.
        if !folderGone {
            do {
                let changes = try await GitTool.changeCount(in: worktree, git: check.git)

                if changes > 0 {
                    return MergedAnswer(goes: false, reason: MergedWorkspaceReason.changes(changes), asked: asked)
                }
            } catch {
                return MergedAnswer(goes: false, reason: MergedWorkspaceReason.gitProblem(ErrorText.plain(error)), asked: asked)
            }

            if await GitTool.hasSubmodules(worktree: worktree, git: check.git) {
                return MergedAnswer(goes: false, reason: MergedWorkspaceReason.submodules, asked: asked)
            }
        }

        guard hasCommits else {
            return MergedAnswer(goes: true, reason: MergedWorkspaceReason.noCommitsAndOld(branch: branch, days: oldAfterDays), asked: asked)
        }

        let reason = folderGone ? MergedWorkspaceReason.mergedAndFolderGone(branch: branch, main: main) : MergedWorkspaceReason.merged(branch: branch, main: main)

        return MergedAnswer(goes: true, reason: reason, asked: asked)
    }

    // git can still refuse a worktree, for example after a change of this moment. That workspace
    // stays with the reason of git. byItself writes the lines of the activity log and keeps the names
    // for the notification.
    private func remove(_ verdicts: [MergedVerdict], byItself: Bool) async -> (verdicts: [MergedVerdict], warnings: [String]) {
        var verdicts = verdicts
        var warnings: [String] = []
        let going = Dictionary(grouping: verdicts.filter(\.goes), by: \.key)

        for (key, items) in going.sorted(by: { $0.key < $1.key }) {
            var kept: [String: String] = [:]

            if byItself {
                for item in items {
                    activity?.write("workspace", MergedWorkspaces.activityLine(name: item.workspace.name, reason: item.reason))
                }
            }

            do {
                let removal = try await removeWorkspaces(host: items[0].host, names: items.map(\.workspace.name))

                warnings += removal.warnings
                kept = Dictionary(removal.kept.map { ($0.name, $0.reason) }) { first, _ in first }
            } catch {
                kept = Dictionary(items.map { ($0.workspace.name, ErrorText.plain(error)) }) { first, _ in first }
            }

            for index in verdicts.indices where verdicts[index].key == key {
                guard let reason = kept[verdicts[index].workspace.name] else {
                    continue
                }

                verdicts[index].goes = false
                verdicts[index].reason = reason
                verdicts[index].refused = true

                if byItself {
                    activity?.write("workspace", MergedWorkspaces.keptLine(name: verdicts[index].workspace.name, reason: reason))
                }
            }

            let removed = items.map(\.workspace.name).filter { kept[$0] == nil }

            if byItself, !removed.isEmpty {
                try? await stateStore.update { $0.mergedRemovalNotices[key, default: []] += removed }
            }
        }

        return (verdicts, warnings)
    }
}
