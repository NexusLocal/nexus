import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces
import Synchronization

// A removal asks a running setup to stop (issue #12). The clone of the setup runs outside the actor.
// So the flag has a lock.
final class SetupStop: Sendable {
    private let stopped = Mutex(false)

    var isStopped: Bool {
        stopped.withLock { $0 }
    }

    func stop() {
        stopped.withLock { $0 = true }
    }
}

// The order of the setups (issue #13). The cases go from first to last. Someone waits for the setup
// of a new workspace and of a retry. Nobody waits for the other setups, for example after a change
// of a site, of a configuration or of the dev domain.
enum SetupPriority: CaseIterable {
    case awaited
    case running
    case stopped

    init(of workspace: Workspace) {
        guard !workspace.awaitsSetup else {
            self = .awaited
            return
        }

        self = workspace.runState == .stopped ? .stopped : .running
    }
}

// One setup that runs now, from its start to the end of its rest (issue #24).
struct RunningSetup {
    let key: String
    let name: String
    // A removal asks the setup of its worktree to stop (issue #12).
    let stop: SetupStop
    // The begin of the start. The line of an install folder in place counts from it (issue #25).
    let began: ContinuousClock.Instant
    // The task of the start, and then the task of the rest. A removal cancels it.
    var task: Task<Void, Never>?
    // The setup had its start and waits for a place for its rest. It runs nothing in that time, so a
    // command in its worktree is then a command of the user.
    var waits = false
    // The settings of the site changed during the setup. The workspace gets a new setup.
    var isOutdated = false
}

// What the start of a setup gives to its rest.
struct StartedSetup {
    let key: String
    var workspace: Workspace
    let stop: SetupStop
    let installs: Bool
    var data: NexusEngine.StartedData?
    var clone: NexusEngine.StartedClone?
    var failure: (any Error)?
}

// One step of the start of a setup, for the line of that start in the activity log.
struct SetupStepTime {
    let step: String
    let began: ContinuousClock.Instant
    let time: Duration
}

// The setup of a workspace, after git adds its worktree. A workspace that Nexus cannot isolate keeps
// its domain, and it shows the reason (D48). A site that is no Laravel application gets no .env
// (D54).
//
// A setup has two parts (issue #24). The start gives the workspace its numbers, its .env, its files
// and its database server. One start runs at a time, so a new workspace waits only for the starts
// before it. The rest waits for the server and the files, runs the installs, checks the
// configuration and runs the commands. The rest of at most setupLimit setups runs at the same time.
extension NexusEngine {
    static let firstWorkspacePort = NexusVariant.current.firstWorkspacePort
    static let firstSharePort = NexusVariant.current.firstSharePort
    static let databasePortName = "database"

    // A setup can take long, so it runs next to the watch of the worktrees. This is the trigger from
    // outside the setups. So it also ends the stop after a result that nexusd could not store.
    func startWorkspaceSetups() {
        setupsHalted = false
        continueWorkspaceSetups()
    }

    private func continueWorkspaceSetups() {
        guard !settingUpWorkspaces else {
            setupAgain = true
            return
        }

        settingUpWorkspaces = true
        Task { await runWorkspaceSetups() }
    }

    // The start of each setup runs here, one after the other. The rest of a setup has its own task.
    private func runWorkspaceSetups() async {
        defer { settingUpWorkspaces = false }

        repeat {
            setupAgain = false

            while !watchingStopped, let next = await nextSetup() {
                await startSetup(of: next)
            }

            await startLinkChanges()
        } while setupAgain
    }

    private func startSetup(of next: (key: String, workspace: Workspace)) async {
        let worktree = next.workspace.worktree
        let stop = SetupStop()
        let begin = ContinuousClock.now
        let owner = Self.processOwner(key: next.key, workspace: next.workspace.name)

        runningSetups[worktree] = RunningSetup(key: next.key, name: next.workspace.name, stop: stop, began: begin)
        openSetups += 1
        setupStepTimes[owner] = nil

        // git can remove the worktree without Nexus. Claude Code does this at the end of a
        // session. The watch finds that removal. The setup then stops (issue #12).
        watchWorktrees()

        // A setup needs the servers of its workspace. So it starts a stopped workspace as a
        // normal start. The workspace stops again at the end of its setup (issue #13).
        let startProblem = await timed("the start of a stopped workspace", owner: owner) { await startForSetup(next.workspace, key: next.key) }

        // A worker reads the .env one time. So a worker that runs during a setup keeps the old
        // values. The workspace is in Preparing now, so the sync stops its programs.
        await timed("the sync of the programs", owner: owner) { await syncBackgroundProcesses().value }

        // A sync can wait for a stop or a probe, and git can move or remove the worktree in
        // that time. A clone for a record that is gone would stay for ever.
        guard !watchingStopped, !stop.isStopped, let workspace = await preparingRecord(like: next.workspace, key: next.key) else {
            endSetupRun(in: worktree)
            setupStepTimes[owner] = nil

            if !watchingStopped {
                await endSetupMarks(key: next.key, name: next.workspace.name)
            }

            openSetups -= 1
            return
        }

        activity?.write("workspace", "Nexus sets up the workspace \(workspace.name).")

        // A removal cancels this task. So a wait or a probe of the setup ends at once.
        let start = Task { await self.runStart(of: workspace, key: next.key, stop: stop, startProblem: startProblem, begin: begin) }

        runningSetups[worktree]?.task = start
        await start.value
        startWaitingRests()
    }

    private func runStart(of workspace: Workspace, key: String, stop: SetupStop, startProblem: String?, begin: ContinuousClock.Instant) async {
        let started = await startSetUp(workspace, key: key, stop: stop, startProblem: startProblem)

        let afterAdd = addedWorkspaces[key]?.last { $0.name == workspace.name }.map { begin - $0.addedAt }

        activity?.write("workspace", Self.startTimeText(workspace.name, total: .now - begin, steps: setupStepTimes.removeValue(forKey: Self.processOwner(key: key, workspace: workspace.name)) ?? [], afterAdd: afterAdd), longest: ActivityLog.longestStepsText)
        runningSetups[workspace.worktree]?.waits = true
        waitingSetups.append(started)
    }

    // The starts run one at a time, so a slow step delays each new workspace after it (issue #24).
    // The activity log names the time of each step.
    func timed<Result>(_ step: String, owner: String, _ work: () async throws -> Result) async rethrows -> Result {
        let begin = ContinuousClock.now
        defer { setupStepTimes[owner, default: []].append(SetupStepTime(step: step, began: begin, time: .now - begin)) }

        return try await work()
    }

    // The steps come in the order of their begin, so the line shows what came after the freeze. A
    // step that ran two times shows two times. Steps that ran at the same time keep the order of
    // their end. A step below 0.05 s is left out. Before the start, Nexus applies the new sites and
    // syncs the programs (issue #25). afterAdd is the time from the add of the record to the begin
    // of the start.
    static func startTimeText(_ name: String, total: Duration, steps: [SetupStepTime], afterAdd: Duration? = nil) -> String {
        let began = afterAdd.map { " It began \(seconds($0)) after Nexus added the workspace." } ?? ""

        return "The start of the setup of the workspace \(name) took \(seconds(total))\(stepsText(steps)).\(began)"
    }

    private static func stepsText(_ steps: [SetupStepTime]) -> String {
        let shown = steps.enumerated()
            .sorted { ($0.element.began, $0.offset) < ($1.element.began, $1.offset) }
            .map(\.element)
            .filter { $0.time >= .milliseconds(50) }
            .map { "\($0.step) \(seconds($0.time))" }

        return shown.isEmpty ? "" : ": \(shown.joined(separator: ", "))"
    }

    // The activity log has the time of this line (issue #25). An agent in the worktree can use
    // vendor/ from that moment. The setup is Ready later.
    static func inPlaceText(_ folder: String, workspace: String, afterBegin: Duration?, took: Duration) -> String {
        let after = afterBegin.map { ", \(seconds($0)) after the begin of its setup" } ?? ""

        return "The clone of \(folder) of the workspace \(workspace) is in place\(after). The clone took \(seconds(took))."
    }

    // The activity log has the time of this line. So it shows if a workspace came before or after
    // the end of a freeze.
    static func freezeEndText(_ instance: String, workspace: String, spares: Int) -> String {
        let made = spares == 0 ? "" : " It made \(spares) spare \(spares == 1 ? "clone" : "clones")."

        return "The freeze of \(instance) for the workspace \(workspace) ended.\(made)"
    }

    private static func seconds(_ time: Duration) -> String {
        "\((time.timeInterval * 10).rounded() / 10) s"
    }

    // A setup that must stop runs its rest at once, also without a free place. That rest ends at its
    // first check, after the clone of the files. So a removal does not wait for other setups, and a
    // stop of nexusd leaves no setup in the wait.
    private func startWaitingRests() {
        while let index = nextWaitingSetup() {
            let started = waitingSetups.remove(at: index)
            let worktree = started.workspace.worktree

            setupRests += 1
            runningSetups[worktree]?.waits = false
            runningSetups[worktree]?.task = Task { await self.runRest(of: started) }
        }
    }

    private func nextWaitingSetup() -> Int? {
        if let stopped = waitingSetups.firstIndex(where: { setupStops(in: $0.workspace.worktree) }) {
            return stopped
        }

        guard setupRests < setupLimit else {
            return nil
        }

        return Self.firstWaitingSetup(in: waitingSetups.map(\.workspace))
    }

    // The order of issue #13, and inside each group the order of the starts.
    static func firstWaitingSetup(in workspaces: [Workspace]) -> Int? {
        SetupPriority.allCases.lazy.compactMap { wanted in
            workspaces.firstIndex { SetupPriority(of: $0) == wanted }
        }.first
    }

    // The place of this setup is free after its last step. Then the next rest starts, and a setup
    // that nobody waits for can run its start.
    private func runRest(of started: StartedSetup) async {
        let worktree = started.workspace.worktree
        let finished = await finishSetUp(started)
        let isOutdated = runningSetups[worktree]?.isOutdated == true

        // The record is in Preparing until its result is stored. No second setup must start for it
        // in that time.
        endingSetups.insert(worktree)
        endSetupRun(in: worktree)
        await endSetup(finished, key: started.key, stop: started.stop, isOutdated: isOutdated)
        endingSetups.remove(worktree)

        setupRests -= 1
        openSetups -= 1
        startWaitingRests()
        continueWorkspaceSetups()
    }

    private func endSetup(_ finished: Workspace, key: String, stop: SetupStop, isOutdated: Bool) async {
        // A stop of nexusd also stops the database servers of a running setup. That failure
        // says nothing about the workspace. So the workspace stays in Preparing for the next
        // start. The line of the stop of nexusd tells why the setup has no end.
        guard !watchingStopped else {
            return
        }

        // The result of a stopped setup says nothing about the workspace. A removal that git
        // refuses starts the setup again. A folder without its .git file gets no new setup.
        // So its record names the repair, unless git removes the worktree now (issue #12).
        if let stopped = Self.stopResult(of: stop, worktree: finished.worktree) {
            activity?.write("workspace", Self.setupEndText(finished.name, result: stopped))

            if stopped == .worktreeGone, FileManager.default.fileExists(atPath: finished.worktree), await !worktreeRemovalCheck(finished.worktree) {
                try? await updateRecord(of: finished.name, key: key) { record in
                    record.state = .notIsolated(Self.noGitFileText)
                }
                publishSites()
            }

            await endSetupMarks(key: key, name: finished.name)
            return
        }

        let result = await store(finished, key: key, isOutdated: isOutdated)
        activity?.write("workspace", Self.setupEndText(finished.name, result: result))

        // A state that nexusd cannot store stops the new setups. The workspace stays in Preparing,
        // and the next trigger tries again. Without this stop, the same workspace would run again
        // and again.
        guard result != .notSaved else {
            setupsHalted = true
            return
        }

        await applyWorkspaceSites()
        publishSites()

        // A change during the setup must stop this workspace before its programs start.
        await checkConfigurations()
        await endSetupMarks(key: key, name: finished.name)
        await syncBackgroundProcesses().value
    }

    // A record without a site or without its folders waits, for example while its disk is not
    // connected. A folder that is not there says nothing about the application in it. A workspace
    // that changes its links waits for that change, because both use its database. The end of the
    // change starts the setups again (Phase 4, 3e). A worktree that git removes now gets no setup. A
    // worktree without its .git file gets none either (issue #12). While a new build of the app waits
    // for the restart of nexusd, no new setup starts. The new nexusd does it (issue #13). A workspace
    // with a setup that runs or that stores its result gets no second setup (issue #24).
    //
    // A setup that nobody waits for comes from a change of a site, and it can start the database
    // servers of a stopped workspace. So it runs its start only when a place for its rest is free.
    // Then at most setupLimit stopped workspaces run for a setup at the same time.
    private func nextSetup() async -> (key: String, workspace: Workspace)? {
        guard updateBuild == nil else {
            return nil
        }

        let state = await stateStore.current()

        guard !setupsHalted else {
            return nil
        }

        let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }
        let sites = resolvedSites(state).map(\.site).filter { exists(ProjectFolder.projectFolder(of: $0)) }
        let keys = Set(sites.map(ProjectFolder.workspaceKey(of:)))
        let waits = { (key: String, workspace: Workspace) in
            self.linkChanges[Self.processOwner(key: key, workspace: workspace.name)] != nil
                || self.isRemoved(workspace.worktree)
                || self.runningSetups[workspace.worktree] != nil
                || self.endingSetups.contains(workspace.worktree)
        }
        let preparing = keys.sorted().flatMap { key in
            (state.worktrees[key]?.workspaces ?? [])
                .filter { $0.state == .preparing && exists("\($0.worktree)/.git") && !waits(key, $0) }
                .map { (key: key, workspace: $0) }
        }

        guard let next = Self.firstSetup(of: preparing) else {
            return nil
        }

        guard SetupPriority(of: next.workspace) == .awaited || setupRests + waitingSetups.count < setupLimit else {
            return nil
        }

        return next
    }

    // Many workspaces can wait for a setup at the same time, for example after a change of a site.
    // A new workspace must not wait for all of these (issue #13). So the order goes over all sites:
    // first the setups that someone waits for, then the running workspaces, then the stopped ones.
    // Inside each group the order of the sites and of their records stays.
    static func firstSetup(of preparing: [(key: String, workspace: Workspace)]) -> (key: String, workspace: Workspace)? {
        SetupPriority.allCases.lazy.compactMap { wanted in
            preparing.first { SetupPriority(of: $0.workspace) == wanted }
        }.first
    }

    // The end of a setup clears the marks of its record (issue #13). A workspace in Preparing keeps
    // them for its next setup. A stopped workspace that Nexus started for a setup that nobody waits
    // for stops again before its programs start. A page, a command or a request during the setup keeps
    // it running for the idle time. So does an open public link, as at the idle check. A WordPress
    // workspace keeps its servers for the change of its links. The check for a removal by git does not
    // count here, because the clone of the setup starts that check.
    private func endSetupMarks(key: String, name: String) async {
        let owner = Self.processOwner(key: key, workspace: name)
        let state = await stateStore.current()

        guard let record = state.worktrees[key]?.workspaces.first(where: { $0.name == name }), record.state != .preparing, record.awaitsSetup || record.setupStart != nil else {
            return
        }

        try? await updateRecord(of: name, key: key) { record in
            if record.state != .preparing {
                record.awaitsSetup = false
                record.setupStart = nil
            }
        }

        let allSites = resolvedSites(state).map(\.site)
        let sites = allSites.filter { ProjectFolder.workspaceKey(of: $0) == key }

        guard let start = record.setupStart, let tracked = trackedWorkspaces(key: key, sites: sites, state: state).first(where: { $0.workspace.name == name }) else {
            return
        }

        let used = useActivity(of: tracked).contains { $0.date >= start.date }
        let keepsRunning = used || tracked.workspace.links?.done == false || ownersWithLinks(state, sites: allSites).contains(owner) || nexusWorks(in: tracked.workspace, owner: owner, includingRemovalCheck: false)

        guard !keepsRunning else {
            return
        }

        _ = try? await stopWorkspaces([(key, name)], after: start.stoppedAfter, cause: "it ran only for its setup")
    }

    func setupStops(in worktree: String) -> Bool {
        watchingStopped || setupStopCheck(for: worktree)()
    }

    // A write of the setup during the delete of git makes git stop with "Directory not empty". git
    // then removes its admin folder anyway. A half-deleted folder stays (issue #12). So the setup
    // stops when a removal asks for it or when the .git file of the worktree is gone. The clone runs
    // outside the actor. So it gets this check as a function.
    func setupStopCheck(for worktree: String) -> @Sendable () -> Bool {
        let stop = runningSetups[worktree]?.stop

        return { stop?.isStopped == true || !FileManager.default.fileExists(atPath: "\(worktree)/.git") }
    }

    // The removal asks the setup of the worktree to stop. It also ends the command of that setup. A
    // setup that waits for its rest runs that rest now, and it ends there.
    func stopSetup(in worktree: String) {
        if let setup = runningSetups[worktree] {
            setup.stop.stop()
            setup.task?.cancel()
            startWaitingRests()
        }

        runningCommands[worktree]?.cancel()
    }

    // A setup works in the worktree: in its start or in its rest. A command there can be a command
    // of that setup. During the wait between the two parts the setup runs nothing.
    func setupWorks(in worktree: String) -> Bool {
        runningSetups[worktree].map { !$0.waits } ?? false
    }

    // A change of the site or a removal of a database server during a setup. The result of that
    // setup is then out of date.
    func markSetupsOutdated(where isOutdated: (RunningSetup) -> Bool) {
        for (worktree, setup) in runningSetups where isOutdated(setup) {
            runningSetups[worktree]?.isOutdated = true
        }
    }

    private func endSetupRun(in worktree: String) {
        runningSetups[worktree] = nil
        watchWorktrees()
    }

    static let noGitFileText = "The worktree has no .git file. So git does not know it. Run git worktree repair in the main checkout. Then click Retry."

    private static func stopResult(of stop: SetupStop, worktree: String) -> SetupResult? {
        guard !stop.isStopped else {
            return .stoppedForRemoval
        }

        return FileManager.default.fileExists(atPath: "\(worktree)/.git") ? nil : .worktreeGone
    }

    // The record of the search can be older than the state. So the current record decides about
    // the start. Returns the reason why the servers do not run. The record keeps the start for a
    // setup that nobody waits for before the servers start. So a stop of nexusd during the setup does
    // not lose it (issue #13). A new workspace and a retry keep the idle time after their setup.
    private func startForSetup(_ workspace: Workspace, key: String) async -> String? {
        guard let current = await preparingRecord(like: workspace, key: key) else {
            return nil
        }

        let owner = Self.processOwner(key: key, workspace: current.name)
        let marksStart = !current.awaitsSetup && current.setupStart == nil && current.runState == .stopped

        if marksStart {
            let start = WorkspaceSetupStart(date: .now, stoppedAfter: current.stoppedAfter)
            try? await updateRecord(of: current.name, key: key) { $0.setupStart = start }
        }

        // Another start can come during the write of the mark, for example a click on Start. That
        // workspace runs for someone, so it keeps no mark. No wait comes between this check and the
        // start.
        let latest = await preparingRecord(like: current, key: key) ?? current
        let startsHere = latest.runState == .stopped && workspaceStarts[owner] == nil
        let problem = await startIfStopped(latest, key: key, cause: "a setup")?.begun.value

        if marksStart, !startsHere || problem != nil {
            try? await updateRecord(of: current.name, key: key) { $0.setupStart = nil }
        }

        return problem
    }

    private func preparingRecord(like workspace: Workspace, key: String) async -> Workspace? {
        await stateStore.current().worktrees[key]?.workspaces.first { record in
            record.name == workspace.name && record.worktree == workspace.worktree && record.state == .preparing
        }
    }

    enum SetupResult: Equatable {
        case stored(WorkspaceState)
        // The settings of the site changed during the setup. The workspace gets a new setup.
        case outdated
        case workspaceRemoved
        case notSaved
        case stoppedForRemoval
        case worktreeGone
    }

    static func setupEndText(_ name: String, result: SetupResult) -> String {
        let preparing = WorkspaceState.preparing.title

        return switch result {
        case .outdated: "The settings of the site changed during the setup of the workspace \(name). Nexus sets it up again."
        case .stored(.preparing): "The setup of the workspace \(name) ended without a result. The workspace stays in \(preparing)."
        case .stored(let state): "The setup of the workspace \(name) ended: \(state.title).\(state.reason.map { " \($0)" } ?? "")"
        case .workspaceRemoved: "The setup of the workspace \(name) ended. The workspace was removed during the setup."
        case .notSaved: "Nexus could not save the result of the setup of the workspace \(name). The workspace stays in \(preparing)."
        case .stoppedForRemoval: "The setup of the workspace \(name) stopped for a removal of its worktree."
        case .worktreeGone: "The setup of the workspace \(name) stopped, because its worktree is gone."
        }
    }

    // A setup can take long, and git can change the branch or move the worktree in that time. So
    // only the results of the setup go into the record. A moved worktree needs a new setup. The
    // worktree can be gone by now. The record then stays gone.
    private func store(_ finished: Workspace, key: String, isOutdated: Bool) async -> SetupResult {
        let stored = isOutdated ? .preparing : finished.state

        do {
            let found = try await stateStore.update { state in
                let records = state.worktrees[key]?.workspaces ?? []

                guard let index = records.firstIndex(where: { $0.name == finished.name && $0.worktree == finished.worktree }) else {
                    return false
                }

                state.worktrees[key]?.workspaces[index].state = stored
                state.worktrees[key]?.workspaces[index].redisIndexes = finished.redisIndexes
                state.worktrees[key]?.workspaces[index].redisInstances = finished.redisInstances
                state.worktrees[key]?.workspaces[index].ports = finished.ports
                state.worktrees[key]?.workspaces[index].warnings = finished.warnings
                state.worktrees[key]?.workspaces[index].finishedCommands = finished.finishedCommands
                state.worktrees[key]?.workspaces[index].commandsEnded = finished.commandsEnded
                state.worktrees[key]?.workspaces[index].backgroundPreset = finished.backgroundPreset
                state.worktrees[key]?.workspaces[index].database = finished.database
                state.worktrees[key]?.workspaces[index].configurationDigest = finished.configurationDigest
                state.worktrees[key]?.workspaces[index].mainConfigurationDigest = finished.mainConfigurationDigest
                state.worktrees[key]?.workspaces[index].links = finished.links
                return true
            }

            guard found else {
                return .workspaceRemoved
            }

            return isOutdated ? .outdated : .stored(stored)
        } catch {
            return .notSaved
        }
    }

    // New keys and new hosts of a site must also reach the workspaces that exist. A second setup
    // keeps the Redis indexes and the ports of a workspace. Each setup of these sites that runs now
    // started with the old values, so it gets a new run.
    // settles: the change comes from an edit of the site, and more edits can follow at once. A
    // workspace in Preparing waits for a setup already. So it keeps its place in the order (issue #13).
    func setUpWorkspacesAgain(keys: Set<String>, settles: Bool = false) async throws {
        markSetupsOutdated { keys.contains($0.key) }

        try await stateStore.update { state in
            for key in keys {
                for index in state.worktrees[key]?.workspaces.indices ?? 0..<0 {
                    state.worktrees[key]?.workspaces[index].state = .preparing
                }
            }
        }

        applySitesSoon()

        guard settles, siteEditSettle > .zero else {
            startWorkspaceSetups()
            return
        }

        let settle = siteEditSettle

        Task {
            try? await Task.sleep(for: settle)
            startWorkspaceSetups()
        }
    }

    // D40: this also works when the setting of the site is off and for a worktree from before the
    // site. A second call changes nothing. So a script can always run it before nexus workspace wait.
    // databases chooses for this workspace only. A workspace that exists keeps its databases.
    // A worktree in one step checks the choice before git makes the worktree. So a refused choice
    // leaves no worktree without a workspace.
    func checkDatabaseChoice(_ databases: WorkspaceDatabaseKind?, of site: Site, state: EngineState) throws {
        let key = ProjectFolder.workspaceKey(of: site)
        let sitesOfKey = resolvedSites(state).map(\.site).filter { ProjectFolder.workspaceKey(of: $0) == key }

        if databases == .empty, Self.isWordPress(sitesOfKey) {
            throw RuntimeError.unsupported("A WordPress site gets a copy of its database or a dump file, because WordPress has no migrations.")
        }

        if databases == .dump, !sitesOfKey.contains(where: { $0.workspaceDump != nil }) {
            throw RuntimeError.unsupported("This site has no dump file. Choose one first, for example: nexus site edit \(site.host) --workspace-dump ~/Dumps/shop.sql.gz")
        }
    }

    func createWorkspace(folder: String, databases: WorkspaceDatabaseKind? = nil) async throws -> String {
        let state = await stateStore.current()
        let path = RealPath.of(URL(filePath: folder, directoryHint: .isDirectory))

        guard let worktree = ProjectFolder.worktree(holding: path)?.root else {
            throw RuntimeError.unsupported("\(path) is in no git worktree. Make one with git worktree add.")
        }

        guard let site = ProjectFolder.locate(URL(filePath: path, directoryHint: .isDirectory), in: resolvedSites(state).map(\.site))?.site,
              let repository = ProjectFolder.repository(of: site) else {
            throw RuntimeError.unsupported("No site of Nexus holds \(worktree). Add the main checkout with nexus site add.")
        }

        guard site.kind != .proxy else {
            throw RuntimeError.unsupported("\(site.host) is a proxy site. A proxy site gets no workspaces, because each workspace would go to the same server.")
        }

        guard let git = await GitTool.executable() else {
            throw RuntimeError.unsupported(GitTool.missing)
        }

        let listed = try await WorktreeList.read(repository: repository.root, git: git)

        // A folder of a site can hold a worktree of another repository. Only the list of git says
        // which worktrees this site has. So a record for that worktree would go at the next check.
        guard let listedWorktree = listed.first(where: { $0.path == worktree }) else {
            throw RuntimeError.unsupported("\(worktree) is no worktree of \(repository.root).")
        }

        guard !listedWorktree.adding else {
            throw RuntimeError.unsupported("git still adds \(worktree). Try again when git worktree add is complete.")
        }

        let key = ProjectFolder.workspaceKey(of: site)

        try checkDatabaseChoice(databases, of: site, state: state)

        // The check and the change are one step, because a check of the worktrees can add the same
        // worktree in between. A new site gets the list that a first check gives it. Without that
        // list, each worktree that it has already would get a workspace. The check of the worktrees
        // gives a moved worktree its workspace back. A new record here would make that check drop the
        // databases of the moved workspace. The check runs after each request.
        let (answer, isNew) = try await stateStore.update { state -> (String, Bool) in
            var record = state.worktrees[key] ?? SiteWorktrees(listed: Set(listed.filter { !$0.adding }.map(\.path)))
            let folderName = (worktree as NSString).lastPathComponent

            if let known = record.workspaces.first(where: { $0.worktree == worktree }) {
                return (databases == nil ? "The workspace \(known.name) exists already." : "The workspace \(known.name) exists already. It keeps its databases.", false)
            }

            let isMoved = { (workspace: Workspace) in
                !listed.contains { $0.path == workspace.worktree } && (workspace.worktree as NSString).lastPathComponent == folderName
            }

            if !record.listed.contains(worktree), let moved = record.workspaces.first(where: isMoved) {
                return ("The workspace \(moved.name) moves to \(worktree).", false)
            }

            let name = Workspace.name(forFolder: folderName, taken: Set(record.workspaces.map(\.name)))

            record.workspaces.append(Workspace(name: name, worktree: worktree, folder: worktree + repository.subfolder, databaseKind: databases, awaitsSetup: true))
            record.listed.insert(worktree)
            state.worktrees[key] = record

            return ("Nexus makes the workspace \(name).", true)
        }

        return Self.afterUpdateWait(answer, waits: isNew && updateBuild != nil)
    }

    // While a new build of the app waits for the restart of nexusd, no setup starts (issue #13).
    static func afterUpdateWait(_ answer: String, waits: Bool) -> String {
        waits ? "\(answer) Its setup starts after the restart of Nexus for its update." : answer
    }

    // The way out of Not isolated, after the user fixes the cause or after a temporary failure.
    // A retry keeps the commands that ran, because a command such as a change of a domain cannot
    // always run two times. newCommands runs each command of the site that did not end well in this
    // workspace yet. A command that ended well never runs again.
    func retryWorkspace(host: String, name: String, newCommands: Bool = false) async throws -> String {
        let state = await stateStore.current()

        guard let site = resolvedSites(state).first(where: { $0.site.host == host })?.site else {
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        let key = ProjectFolder.workspaceKey(of: site)

        guard state.worktrees[key]?.workspaces.contains(where: { $0.name == name }) == true else {
            throw RuntimeError.unsupported("\(host) has no workspace \(name).")
        }

        // Someone waits for a retry. So it comes before the other setups, and the workspace keeps
        // running after it (issue #13).
        try await stateStore.update { state in
            if let index = state.worktrees[key]?.workspaces.firstIndex(where: { $0.name == name }) {
                state.worktrees[key]?.workspaces[index].state = .preparing
                state.worktrees[key]?.workspaces[index].configurationDigest = nil
                state.worktrees[key]?.workspaces[index].awaitsSetup = true
                state.worktrees[key]?.workspaces[index].setupStart = nil

                if newCommands {
                    state.worktrees[key]?.workspaces[index].commandsEnded = false
                }
            }
        }

        applySitesSoon()
        startWorkspaceSetups()

        let answer = newCommands ? "Nexus sets up the workspace \(name) again and runs each command that did not run there yet." : "Nexus sets up the workspace \(name) again."
        return Self.afterUpdateWait(answer, waits: updateBuild != nil)
    }

    // The start of a setup (issue #24). It gives the workspace its numbers, its .env, the start of
    // the clone of its files and its database server. It does not wait for that server or for the
    // end of the clone. A failure goes to the rest, which ends the setup with that reason.
    // startProblem is the reason why a start of the stopped workspace did not start its servers, for
    // example an update of an instance. The setup then ends with that reason, as after each other
    // refusal.
    private func startSetUp(_ workspace: Workspace, key: String, stop: SetupStop, startProblem: String?) async -> StartedSetup {
        var workspace = workspace
        workspace.warnings = []
        // Only the first setup and a retry install packages (decision 11 of group 12). The digest is
        // there after a setup ended, and a retry clears it. A later setup comes from a change of a
        // file, for example while the user runs composer install. Two installs at the same time in
        // one folder break vendor.
        let installs = workspace.configurationDigest == nil
        let owner = Self.processOwner(key: key, workspace: workspace.name)
        await timed("the choice of the database", owner: owner) { await chooseDatabaseKind(of: &workspace, key: key) }

        // The setup reads the main checkout after this line. So a fix there during the setup counts.
        if let folders = await fileFolders(of: workspace, key: key) {
            workspace.mainConfigurationDigest = await timed("the digest of the main checkout", owner: owner) {
                Self.configurationDigest(of: folders.application, in: folders.applicationRoot)
            }
        }

        var installFolders: StartedClone?
        var clone: StartedClone?
        var data: StartedData?
        var failure: (any Error)?

        do {
            if let startProblem {
                throw RuntimeError.unsupported(startProblem)
            }

            installFolders = await timed("the start of the clone of vendor", owner: owner) { await startCloneOfInstallFolders(into: &workspace, key: key, installs: installs) }

            data = try await writeEnvAndStartData(of: &workspace, key: key) { workspace, copiedFiles in
                await self.removeClonedCopies(of: copiedFiles, madeBy: installFolders)
                clone = await self.startClone(into: &workspace, key: key, installs: installs, leavingOut: copiedFiles, after: installFolders)
            }

            // A workspace without a .env gets its files too.
            if data == nil {
                clone = await startClone(into: &workspace, key: key, installs: installs, after: installFolders)
            }
        } catch {
            failure = error
        }

        return StartedSetup(key: key, workspace: workspace, stop: stop, installs: installs, data: data, clone: Self.joined(installFolders, clone), failure: failure)
    }

    // The rest of a setup (issue #24): the wait for the database server and for the clone of the
    // files, the installs, the check of the configuration and the commands of the site.
    // The rest gets a line of its own with its steps in the activity log, as the start has (issue
    // #25).
    private func finishSetUp(_ started: StartedSetup) async -> Workspace {
        var workspace = started.workspace
        let key = started.key
        let installs = started.installs
        let begin = ContinuousClock.now
        let owner = Self.restStepOwner(key: key, workspace: workspace.name)
        defer {
            activity?.write("workspace", Self.restTimeText(workspace.name, total: .now - begin, steps: setupStepTimes.removeValue(forKey: owner) ?? []), longest: ActivityLog.longestStepsText)
        }

        do {
            if let failure = started.failure {
                throw failure
            }

            // A removal can ask for a stop while the setup waits for its rest.
            guard !setupStops(in: workspace.worktree) else {
                throw CancellationError()
            }

            let written = try await finishData(started.data, of: &workspace, key: key)

            // A script of an install can use the database of the main site. The branch can need the
            // packages of that install to load its configuration, so a failed probe here says
            // nothing. The check after the install decides then. WordPress loads only in the last
            // check, because Bedrock has WordPress itself in its packages.
            await cloneFiles(into: &workspace, key: key, started: started.clone, installs: installs) { workspace in
                if let written, written.wordPress == nil {
                    try? await timed("the check of the configuration before the install", owner: owner) {
                        try await checkConfiguration(of: written, in: &workspace, key: key)
                    }
                }
            }

            if let folder = await fileFolders(of: workspace, key: key)?.worktree {
                workspace.configurationDigest = Self.digestAfterClone(workspace.configurationDigest, of: folder, in: workspace.worktree)
            }

            if let written {
                await rewriteChosenEnvFiles(written, in: &workspace)
                try await timed("the check of the configuration", owner: owner) {
                    try await checkConfiguration(of: written, in: &workspace, key: key)
                }
            }

            await timed("the commands of the site", owner: owner) {
                await runCommands(of: &workspace, database: written?.database, key: key)
            }

            // A command or an install that failed gives a warning, and it runs again in the next setup.
            // So a change that it makes must not start that setup, because the setups would then not
            // end. The .env must still get the values of the workspace back.
            if let written,
               !workspace.warnings.isEmpty,
               workspace.state == .preparing,
               Self.configurationDigest(of: written.folder, in: workspace.worktree) != workspace.configurationDigest,
               let rewritten = try await timed("the second write of the .env", owner: owner, { try await writeEnvAndCopyData(of: &workspace, key: key) }) {
                try await timed("the second check of the configuration", owner: owner) {
                    try await checkConfiguration(of: rewritten, in: &workspace, key: key)
                }
            }

            workspace.warnings += (written?.warnings ?? []).filter { !workspace.warnings.contains($0) }

            // A worktree that is gone got no check of its configuration. Its disk can come back, so
            // the record waits in Preparing.
            if workspace.state == .preparing, FileManager.default.fileExists(atPath: workspace.worktree) {
                workspace.state = .ready
            }
        } catch {
            // The clones can still run when a later step fails. The setup ends after the clones. So
            // a removal that waits for the setup does not meet a clone.
            _ = await started.clone?.warnings.value
            _ = try? await started.data?.servers.value

            // A failure in a worktree that went away says nothing about the workspace.
            if FileManager.default.fileExists(atPath: workspace.worktree) {
                workspace.state = Self.adding(ErrorText.plain(error), to: workspace.state)
            }

            // An old digest would give a new setup after each setup that fails.
            if let folder = await fileFolders(of: workspace, key: key)?.worktree {
                workspace.configurationDigest = Self.configurationDigest(of: folder, in: workspace.worktree)
            }
        }

        return workspace
    }

    private func workspaceDumpFile(key: String) async throws -> URL {
        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site).filter { ProjectFolder.workspaceKey(of: $0) == key }

        guard let path = sites.firstNonNil(\.workspaceDump) else {
            throw RuntimeError.unsupported("\(WorkspaceDumpText.gone) This site has no dump file. Choose one under Dump file, and then click Retry.")
        }

        return URL(filePath: path, directoryHint: .notDirectory)
    }

    // The .env and the data of the workspace in one call, for a second write in the rest of a setup.
    private func writeEnvAndCopyData(of workspace: inout Workspace, key: String) async throws -> WrittenEnv? {
        try await finishData(try await writeEnvAndStartData(of: &workspace, key: key), of: &workspace, key: key)
    }

    // The steps after this one can take minutes. A change in that time gives a new setup. So an edit
    // of the .env does not stay in a workspace that is Ready.
    // beforeServers gets the SQLite files that this step copies. It starts the clone of the files.
    // That clone runs while the database servers start (issue #11).
    // This step starts the clone of each database instance and of each database server of the
    // workspace in a task of its own. The starts run one at a time, and a freeze on a busy Mac took
    // 5 s. So the next start does not wait for the freeze (issue #25). A queue for each instance
    // keeps one clone of that instance at a time. The rest waits for the task, but not until a
    // server takes connections (issue #24). Returns nil when the workspace has no .env.
    private func writeEnvAndStartData(of workspace: inout Workspace, key: String, beforeServers: (inout Workspace, [String]) async -> Void = { _, _ in }) async throws -> StartedData? {
        guard !setupStops(in: workspace.worktree) else {
            throw CancellationError()
        }

        guard let written = try await writeEnvFile(of: &workspace, key: key) else {
            return nil
        }

        let owner = Self.processOwner(key: key, workspace: workspace.name)
        let worktree = workspace.worktree

        workspace.configurationDigest = await timed("the digest of the worktree", owner: owner) {
            Self.configurationDigest(of: written.folder, in: worktree)
        }
        await timed("the start of the clone of the files", owner: owner) { await beforeServers(&workspace, written.sqliteFiles.map(\.to)) }
        let emptying = workspace.databaseKind?.startsEmpty == true

        // Only a server with the main database loads the dump, for example not a SQLite file.
        let loadsDump = written.servers.contains { server in written.databases.contains { $0.port == server.mainPort && $0.isDefault } }

        if workspace.databaseKind == .dump, !loadsDump {
            throw RuntimeError.unsupported("\(WorkspaceDumpText.failed) The main database of this site is not on a MySQL, MariaDB or PostgreSQL instance of Nexus. So Nexus has no database for the dump. Choose another choice under Databases.")
        }

        let name = workspace.name
        let servers = Task { [written] in
            try await self.startServers(of: written, workspace: name, key: key)
        }

        // A step that fails here ends the start without the task. So a removal must not meet its
        // clone afterwards.
        do {
            for file in written.sqliteFiles {
                guard !setupStops(in: workspace.worktree) else {
                    throw CancellationError()
                }

                try await clone(file, in: written.folder, git: written.git, into: &workspace, empty: emptying)
            }
        } catch {
            _ = try? await servers.value
            throw error
        }

        return StartedData(written: written, servers: servers)
    }

    // The servers of the start, one after the other. Their steps get a line of their own in the
    // activity log, because the line of the start comes before them.
    private func startServers(of written: WrittenEnv, workspace: String, key: String) async throws -> [StartedServer?] {
        guard !written.servers.isEmpty else {
            return []
        }

        let begin = ContinuousClock.now
        let owner = Self.serverStepOwner(key: key, workspace: workspace)
        defer {
            activity?.write("workspace", Self.serverTimeText(workspace, total: .now - begin, steps: setupStepTimes.removeValue(forKey: owner) ?? []), longest: ActivityLog.longestStepsText)
        }

        var servers: [StartedServer?] = []

        for server in written.servers {
            servers.append(try await startServer(of: server.tools, port: server.port, databases: written.databases.filter { $0.port == server.mainPort }, workspace: workspace, key: key))
        }

        return servers
    }

    // The steps of the clones of the database instances, apart from the steps of the start.
    static func serverStepOwner(key: String, workspace: String) -> String {
        "\(processOwner(key: key, workspace: workspace))#servers"
    }

    static func serverTimeText(_ name: String, total: Duration, steps: [SetupStepTime]) -> String {
        "The database servers of the workspace \(name) started after \(seconds(total))\(stepsText(steps))."
    }

    // The steps of the rest of a setup, apart from the steps of its start (issue #25). Up to
    // setupLimit rests run at the same time.
    static func restStepOwner(key: String, workspace: String) -> String {
        "\(processOwner(key: key, workspace: workspace))#rest"
    }

    static func restTimeText(_ name: String, total: Duration, steps: [SetupStepTime]) -> String {
        "The rest of the setup of the workspace \(name) took \(seconds(total))\(stepsText(steps))."
    }

    // The wait for each database server of the workspace, and the work in its databases: an empty
    // database, the load of the dump or the check that the database of the application is there.
    private func finishData(_ data: StartedData?, of workspace: inout Workspace, key: String) async throws -> WrittenEnv? {
        guard let data else {
            return nil
        }

        var written = data.written
        let emptying = workspace.databaseKind?.startsEmpty == true
        let dump = workspace.databaseKind == .dump ? workspaceDumpSource(key: key, wordPress: written.wordPress) : nil
        let owner = Self.processOwner(key: key, workspace: workspace.name)
        let restOwner = Self.restStepOwner(key: key, workspace: workspace.name)
        let servers = try await timed("the wait for the start of the database servers", owner: restOwner) { try await data.servers.value }

        for (server, started) in zip(written.servers, servers) {
            guard let started else {
                continue
            }

            let links = try await timed("the wait for \(server.tools.id)", owner: restOwner) {
                try await finishServer(started, of: server.tools, databases: written.databases.filter { $0.port == server.mainPort }, workspace: workspace.name, key: key, emptying: emptying, dump: dump, owner: owner)
            }

            if let links {
                workspace.links = links
            }
        }

        // A network changes its links with WP-CLI after the load (owner, 2026-11-09). Its domain in
        // the dump is the domain of the live site, not of the main site.
        if workspace.databaseKind == .dump, let network = written.wordPress?.network, let check = await storedDumpCheck(key: key), check.isNetwork {
            written.wordPress?.network = (check.networkDomain ?? network.from, network.to)
            written.wordPress?.dumpURLs = check.liveURLs
        }

        return written
    }

    // The file of the site, and for WordPress the filter of the links of the live site.
    private func workspaceDumpSource(key: String, wordPress: WordPressWrite?) -> WorkspaceDumpSource {
        let site = wordPress.map { (url: $0.url, siteURL: $0.siteURL, isNetwork: $0.network != nil) }

        return { [weak self] in
            guard let self else {
                throw CancellationError()
            }

            let file = try await self.workspaceDumpFile(key: key)

            guard let site else {
                return (file, nil)
            }

            let check = try await self.workspaceDumpCheck(key: key)

            guard check.isNetwork == site.isNetwork else {
                let problem = check.isNetwork ? "The dump is of a WordPress network, and this site is no network." : "This site is a WordPress network, and the dump is of a single site."
                throw RuntimeError.unsupported("\(WorkspaceDumpText.failed) \(problem)")
            }

            guard !check.isNetwork else {
                return (file, nil)
            }

            let plan = SQLDumpFilter.Plan(prefix: check.prefix, rules: check.rules(home: site.url, siteURL: site.siteURL), columns: check.postsColumns)
            return (file, WorkspaceDumpLinks(plan: plan, fallbackURLs: check.fallbackURLs, to: site.url))
        }
    }

    private func storedDumpCheck(key: String) async -> WordPressDumpCheck? {
        resolvedSites(await stateStore.current()).map(\.site).first { ProjectFolder.workspaceKey(of: $0) == key && $0.workspaceDump != nil }?.workspaceDumpCheck
    }

    // The plan comes from the main checkout, because a new worktree has no vendor folder at that
    // moment. The application in the worktree reads the configuration of its branch. That branch can
    // have a fixed name, or a key that the plan does not know (D48). A repository in the public
    // folder holds no application, so its worktree has no configuration to check.
    private func checkConfiguration(of written: WrittenEnv, in workspace: inout Workspace, key: String) async throws {
        guard !setupStops(in: workspace.worktree), workspace.state == .preparing else {
            return
        }

        if let wordPress = written.wordPress {
            try await checkWordPressWorkspace(wordPress, folder: written.folder, in: &workspace, key: key)
            return
        }

        if written.site.kind == .node {
            try await checkNodeEnvFiles(of: written, in: &workspace)
            return
        }

        guard written.repositoryHoldsApplication else {
            return
        }

        let probed = try await configuration(of: written.site, folder: written.folder)
        let ownPorts = Set(written.servers.map(\.port))
        let plan = try await envPlan(workspace: workspace.name, configuration: probed, mainFolder: written.folder, workspaceFolder: written.folder, realMainFolder: written.mainFolder, servers: written.servers, ownKeys: written.ownKeys)
        let newKeys = plan.isolatingKeys.subtracting(written.isolatingKeys).sorted()
        var problems = plan.problems + newKeys.map { "The key \($0) is not in the configuration of the main checkout. So Nexus does not change it." }

        if problems.isEmpty {
            let defaultConnection = probed.settings["database.default"]?.value.description

            problems = try await checkServers(plan, of: (written.site, written.folder, defaultConnection), ownPorts: ownPorts)
        }

        if !problems.isEmpty {
            workspace.state = .notIsolated((["The configuration of this worktree is different from the main checkout."] + problems).joined(separator: " "))
            return
        }

        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site).filter { ProjectFolder.workspaceKey(of: $0) == key }

        let env = EnvFile.values(of: URL(filePath: written.folder, directoryHint: .isDirectory).appending(path: ".env"))

        if let warning = Self.appURLWarning(probed, siteHosts: sites.flatMap(\.hosts), siteHost: written.site.host, env: env), !workspace.warnings.contains(warning) {
            workspace.warnings.append(warning)
        }
    }

    // A workspace serves its own host. Nexus changes each value of the .env that holds a host of the
    // site. A key that holds only a part of the host, for example APP_HOST=shop in
    // APP_URL=https://${APP_HOST}.test, keeps the URL of the main site. Links of the workspace then
    // lead to the main site (decision 19 of group 12). Another host, for example localhost, is no
    // sign of this. APP_URL can read more keys, for example APP_SCHEME. The warning names the key
    // whose value in env is a part of the host.
    static func appURLWarning(_ configuration: LaravelConfiguration, siteHosts: [String], siteHost: String, env: [String: String] = [:]) -> String? {
        guard let setting = configuration.settings["app.url"],
              let host = URLComponents(string: setting.value.description)?.host?.lowercased(),
              siteHosts.map({ $0.lowercased() }).contains(host) else {
            return nil
        }

        let others = setting.keys.filter { $0 != "APP_URL" }
        let holdsHost = others.first { key in env[key].map { !$0.isEmpty && host.contains($0.lowercased()) } == true }

        guard let key = holdsHost ?? others.first ?? setting.keys.first else {
            return "APP_URL of this workspace is \(setting.value.description), the URL of the main site. config/app.php sets it, so Nexus cannot change it."
        }

        return "APP_URL of this workspace is \(setting.value.description), the URL of the main site. It comes from \(key). Give \(key) a value for the workspaces with: nexus site edit \(siteHost) --workspace-key \(key)=<value>. The value can use {host} and {workspace}."
    }

    private static func adding(_ problem: String, to state: WorkspaceState) -> WorkspaceState {
        guard case .notIsolated(let reason) = state else {
            return .notIsolated(problem)
        }

        return .notIsolated("\(reason) \(problem)")
    }

    // The record goes to the state at once, and it finds the workspace by name. A stop of nexusd
    // or a moved worktree must not lose it.
    func updateRecord(of workspace: String, key: String, _ change: @escaping @Sendable (inout Workspace) -> Void) async throws {
        try await stateStore.update { state in
            if let index = state.worktrees[key]?.workspaces.firstIndex(where: { $0.name == workspace }) {
                change(&state.worktrees[key]!.workspaces[index])
            }
        }
    }

    // A SQLite file in write-ahead mode has its last changes in a second file. The backup puts them
    // in one file. A rollback journal shows a write that runs now or that a crash ended. A clone
    // then holds a part of that write. The application in the worktree makes its own write-ahead
    // file later, so git must ignore that name too. A write-ahead file that stays there does not
    // belong to the new file. copyfile copies a symbolic link as a link, and the workspace would
    // then write into the file of the main site. A step before this one can take a moment, and git
    // can remove or move the worktree in that time. A clone would make that folder again. With empty,
    // the workspace gets an empty file, and SQLite treats an empty file as a new database.
    func clone(_ file: WorkspaceFile, in folder: String, git: URL, into workspace: inout Workspace, empty: Bool = false) async throws {
        let manager = FileManager.default

        guard manager.fileExists(atPath: folder), manager.fileExists(atPath: file.from), !manager.fileExists(atPath: file.to) else {
            return
        }

        let source = RealPath.of(URL(filePath: file.from))
        let hasWriteAheadFile = manager.fileExists(atPath: "\(source)-wal")
        let hasJournal = manager.fileExists(atPath: "\(source)-journal")
        let targets = hasWriteAheadFile ? [file.to, "\(file.to)-wal"] : [file.to]

        for target in targets {
            let path = String(target.dropFirst(folder.count + 1))

            guard try await GitTool.ignores(path, in: folder, git: git) else {
                workspace.state = Self.adding("git does not ignore \(path), so Nexus does not clone that file.", to: workspace.state)
                return
            }
        }

        try? manager.removeItem(atPath: "\(file.to)-wal")
        try? manager.removeItem(atPath: "\(file.to)-shm")

        guard !empty else {
            guard manager.createFile(atPath: file.to, contents: nil) else {
                throw RuntimeError.unsupported("Nexus cannot write \(file.to).")
            }

            return
        }

        // Another program can make the file in the worktree during the clone. That file stays.
        do {
            guard hasWriteAheadFile || hasJournal else {
                try await Self.cloneOutsideTheActor(source, to: file.to)
                return
            }

            try await FileClone.backUpSQLiteFile(source, to: file.to, readOnly: hasWriteAheadFile)
        } catch FileCloneError.targetExists {
            return
        }
    }

    // Between two disks or on a disk without APFS, a clone is a normal copy that can take long.
    static func cloneOutsideTheActor(_ source: String, to target: String, preparing prepare: @escaping @Sendable (String) throws -> Void = { _ in }) async throws {
        try await Task.detached { try FileClone.clone(source, to: target, preparing: prepare) }.value
    }

    struct WrittenEnv {
        let servers: [(tools: DatabaseTools, mainPort: Int, port: Int)]
        let databases: [WorkspaceDatabase]
        let sqliteFiles: [WorkspaceFile]
        let folder: String
        let git: URL
        let database: String?
        let site: Site
        let isolatingKeys: Set<String>
        let mainFolder: String
        let repositoryHoldsApplication: Bool
        // What the workspace shares with the main site without a Not isolated state. The setup
        // adds it after the commands, because a warning before them means a failed command.
        var warnings: [String] = []
        // What the check of a WordPress workspace needs (Phase 4, 3e).
        var wordPress: WordPressWrite?
        // The changes of the .env, for the .env files that a site names as workspace files.
        var envRewrite: (hosts: [HostRewrite], keys: [String: String])?
        var ownKeys: [String: String] = [:]
    }

    // The .env of the start of a setup, with the clone of each server in the order of servers. A
    // server without a clone has nil.
    struct StartedData {
        var written: WrittenEnv
        // The clone of each instance runs after the start (issue #25). The rest waits for it.
        let servers: Task<[StartedServer?], any Error>
    }

    static func ownKeyValues(of sites: [Site]) -> [String: String] {
        Dictionary(sites.flatMap { $0.workspaceKeys ?? [] }.map { ($0.key, $0.value) }) { _, last in last }
    }

    // Returns nil when the workspace has no .env, so nothing after this step applies to it.
    private func writeEnvFile(of workspace: inout Workspace, key: String) async throws -> WrittenEnv? {
        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site).filter { ProjectFolder.workspaceKey(of: $0) == key }

        guard let site = sites.first else {
            return nil
        }

        if site.kind == .node {
            return try await writeNodeEnvFiles(of: &workspace, site: site, sites: sites, key: key, state: state)
        }

        if Self.isWordPress(sites) {
            return try await writeWordPressConfig(of: &workspace, site: site, sites: sites, key: key, state: state)
        }

        // A site that is no Laravel application gets no .env, but its commands can use a port.
        let application = site.kind == .php ? LaravelProject.root(containing: URL(filePath: ProjectFolder.projectFolder(of: site), directoryHint: .isDirectory)) : nil

        guard let main = application else {
            // A checkout in the main checkout can remove these files for a moment. A workspace with a
            // check of its configuration must not lose that check then. Only a Retry accepts this.
            if site.kind == .php, workspace.configurationDigest != nil {
                throw RuntimeError.unsupported("The main checkout holds no Laravel application now. Restore it. When this site is no Laravel application any more, use Retry.")
            }

            workspace.backgroundPreset = []
            workspace.database = nil
            workspace.configurationDigest = nil
            workspace.mainConfigurationDigest = nil
            workspace = try await assignNumbers(to: workspace, key: key, portTexts: Self.textsWithPorts(of: sites, preset: []))

            return nil
        }

        let mainFolder = RealPath.of(main)
        let folder = Self.applicationFolder(mainFolder, of: site, in: workspace)
        let owner = Self.processOwner(key: key, workspace: workspace.name)

        // The answer of the main checkout is the same for each new workspace while its files do
        // not change. The starts run one at a time, so a new probe for each one made 25 new
        // workspaces wait about a minute longer on a busy Mac (issue #24). The check of the
        // worktree in the rest of the setup still runs its own probe.
        let probed = try await timed("the configuration", owner: owner) { try await shownConfiguration(of: site, folder: mainFolder) }
        let plan = try await timed("the plan", owner: owner) {
            try await envPlan(workspace: workspace.name, configuration: probed, mainFolder: mainFolder, workspaceFolder: folder, ownKeys: Self.ownKeyValues(of: sites))
        }

        guard let git = await GitTool.executable() else {
            throw RuntimeError.unsupported(GitTool.missing)
        }

        // These checks do not depend on each other, and each one waits for a program. The starts
        // run one at a time, so together they save up to a second for each new workspace on a busy
        // Mac (issue #24). Redis comes after the check of git, because it can start Redis.
        async let ignoresEnv = timed("git", owner: owner) { try await GitTool.ignores(".env", in: folder, git: git) }
        async let preset = timed("the background processes", owner: owner) { await presetCommands(probed, in: folder) }
        async let foundInstances = timed("the plan", owner: owner) { try await serverInstances(of: plan) }

        guard try await ignoresEnv else {
            workspace.state = .notIsolated("git does not ignore .env, so Nexus does not write that file.")
            workspace.configurationDigest = Self.configurationDigest(of: folder, in: workspace.worktree)
            return nil
        }

        let ownKeys = sites.flatMap { $0.workspaceKeys ?? [] }
        let earlierRedisIndexes = workspace.redisIndexesOnInstances
        let current = workspace
        let redis = try await timed("Redis", owner: owner) { try await redisChoice(for: plan, of: current) }
        let instances = try await foundInstances

        workspace.backgroundPreset = await preset
        workspace.database = plan.database

        // The names of a workspace and of the main site are the same (D66). So a command needs the
        // port of the server with the main database to reach the database of the workspace.
        let mainPort = plan.databases.first(where: \.isDefault)?.port
        let choosing = workspace

        workspace = try await timed("the ports", owner: owner) {
            try await assignNumbers(
                to: choosing,
                key: key,
                redis: redis,
                portTexts: Self.textsWithPorts(of: sites, preset: choosing.backgroundPreset ?? []),
                servers: instances.map(\.tools.id),
                databaseServer: instances.first { $0.mainPort == mainPort }?.tools.id
            )
        }

        let servers = instances.compactMap { instance in
            workspace.ports[instance.tools.id].map { (tools: instance.tools, mainPort: instance.mainPort, port: $0) }
        }

        // The file is read after the waits above, because a start of Redis can take long and the
        // user can change the .env of the worktree in that time.
        let target = "\(folder)/.env"
        let source = FileManager.default.fileExists(atPath: target) ? target : "\(mainFolder)/.env"
        let text = try Self.envText(of: source)
        let host = workspace.hosts(of: sites, tld: state.tld).first ?? ""
        let own = WorkspaceKeys.expanded(ownKeys, workspace: workspace.name, host: host, database: plan.database, ports: workspace.ports)
        let pairs = Workspace.hostPairs(of: sites, workspace: workspace.name, tld: state.tld)
        let hosts = (pairs + Workspace.pairsFromOtherTLDs(pairs, tld: state.tld)).map { HostRewrite(from: $0.from, to: $0.to) }
        let serverKeys = servers.flatMap { server in (plan.serverPortKeys[server.mainPort] ?? []).map { ($0, String(server.port)) } }
        let urlKeys = Self.serverURLValues(of: plan, in: text, servers: servers)
        let mail = plan.mailKeys.mapValues { $0.replacing(WorkspaceEnvPlan.hostPlaceholder, with: host) }
        let isolating = plan.keys
            .merging(serverKeys) { _, port in port }
            .merging(urlKeys.values) { _, url in url }
            .merging(workspace.redisIndexes.mapValues(String.init)) { _, redis in redis }
            .merging(mail) { database, _ in database }
        let reverb = workspace.ports["reverb"].map { port in Dictionary(uniqueKeysWithValues: plan.reverbPortKeys.map { ($0, String(port)) }) } ?? [:]
        let keys = isolating.merging(reverb) { isolating, _ in isolating }.merging(own) { _, own in own }

        guard !setupStops(in: workspace.worktree) else {
            throw CancellationError()
        }

        try await timed("the write of the .env", owner: owner) {
            try Data(EnvRewrite.apply(to: text, hosts: hosts, keys: keys).utf8).write(to: URL(filePath: target), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: Self.permissions(of: source)], ofItemAtPath: target)
        }

        await emptyRedisIndexes(earlierRedisIndexes.subtracting(workspace.redisIndexesOnInstances).filter { !plan.mainRedisIndexes.contains($0.index) })

        let replaced = isolating.keys.filter { keys[$0] != isolating[$0] }.sorted()
        let problems = plan.problems
            + urlKeys.problems
            + replaced.map { "The key \($0) of the site replaces the value that isolates this workspace." }
            + Self.cachedConfigurationProblem(in: folder)

        if !problems.isEmpty {
            workspace.state = .notIsolated(problems.joined(separator: " "))
        }

        // The application does not use a clone of a file when a key of the site replaces its path.
        // Another key can still have that path.
        let unused = Set(replaced.compactMap { isolating[$0] }).subtracting(keys.values)

        return WrittenEnv(
            servers: servers,
            databases: plan.databases,
            sqliteFiles: plan.sqliteFiles.filter { !unused.contains($0.to) },
            folder: folder,
            git: git,
            database: plan.database,
            site: site,
            isolatingKeys: plan.isolatingKeys,
            mainFolder: mainFolder,
            repositoryHoldsApplication: ProjectFolder.repository(of: site).map { RealPath.contains($0.root, mainFolder) } ?? false,
            warnings: plan.warnings,
            envRewrite: (hosts, keys),
            ownKeys: Self.ownKeyValues(of: sites)
        )
    }

    // The probe checks the main checkout. A worktree can have its own cached configuration, and the
    // application then does not read the .env that Nexus writes.
    private static func cachedConfigurationProblem(in folder: String) -> [String] {
        guard FileManager.default.fileExists(atPath: "\(folder)/bootstrap/cache/config.php") else {
            return []
        }

        return ["The worktree has bootstrap/cache/config.php, so the application ignores the .env of the workspace. Run php artisan config:clear in the worktree."]
    }

    // The .env names these values from now on, and a stop of nexusd must not lose them. A later
    // setup would then take a new index for a workspace that wrote to the first one, and no record
    // would name that first index.
    func recordAssignments(of workspace: Workspace, key: String) async throws {
        try await updateRecord(of: workspace.name, key: key) { record in
            record.redisIndexes = workspace.redisIndexes
            record.redisInstances = workspace.redisInstances
            record.ports = workspace.ports
            record.backgroundPreset = workspace.backgroundPreset
            record.database = workspace.database
        }
    }

    // The ports and the Redis indexes of a workspace. The read of the state, the choice and the
    // write to the record are one turn in a queue (issue #24). So two setups at the same time never
    // get the same number. A turn waits only for the state, never for a service or for a program.
    // redis is nil when the Redis indexes stay as they are. databaseServer is the instance whose
    // server has the main database. Returns the workspace with its numbers.
    func assignNumbers(to workspace: Workspace, key: String, redis: RedisChoice? = nil, portTexts: [String], servers: [String] = [], databaseServer: String? = nil) async throws -> Workspace {
        try await numberQueue.run {
            try await self.chooseNumbers(of: workspace, key: key, redis: redis, portTexts: portTexts, servers: servers, databaseServer: databaseServer)
        }.value
    }

    private func chooseNumbers(of workspace: Workspace, key: String, redis: RedisChoice?, portTexts: [String], servers: [String], databaseServer: String?) async throws -> Workspace {
        var chosen = workspace
        let state = await stateStore.current()

        if let redis {
            chosen.redisIndexes = try redisIndexes(redis, of: chosen, state: state)
            chosen.redisInstances = redis.instances
        }

        chosen.ports = workspacePorts(for: portTexts, servers: servers, of: chosen, state: state)

        if let databaseServer {
            chosen.ports[Self.databasePortName] = chosen.ports[databaseServer]
        }

        try await recordAssignments(of: chosen, key: key)
        return chosen
    }

    // The ports of the programs of a main checkout come from the same queue. The plan is in its map
    // before the turn ends. So the setup that chooses next sees these ports.
    func storeMainPlan(_ plan: MainProcessPlan, portNames: [String], keeping kept: [String: Int], key: String, ofDevServer: Bool) async -> MainProcessPlan {
        await numberQueue.runWithoutFailure {
            await self.chooseMainPorts(of: plan, portNames: portNames, keeping: kept, key: key, ofDevServer: ofDevServer)
        }.value
    }

    private func chooseMainPorts(of plan: MainProcessPlan, portNames: [String], keeping kept: [String: Int], key: String, ofDevServer: Bool) async -> MainProcessPlan {
        var plan = plan

        plan.ports = freePorts(for: portNames, keeping: kept, in: await stateStore.current())

        if ofDevServer {
            mainDevServerPlans[key] = plan
        } else {
            mainProcessPlans[key] = plan
        }

        return plan
    }

    // The application has the same path in the worktree as in the repository. A repository in the
    // public folder holds no application, so the folder of the workspace is the nearest place.
    static func applicationFolder(_ mainFolder: String, of site: Site, in workspace: Workspace) -> String {
        guard let root = ProjectFolder.repository(of: site)?.root, RealPath.contains(root, mainFolder) else {
            return workspace.folder
        }

        return workspace.worktree + mainFolder.dropFirst(root.count)
    }

    // A file that Nexus cannot read is no empty file. The write would replace its lines.
    static func envText(of file: String) throws -> String {
        guard FileManager.default.fileExists(atPath: file) else {
            return ""
        }

        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
            throw RuntimeError.unsupported("Nexus cannot read \(file) as UTF-8 text. So Nexus does not use its lines and does not change it.")
        }

        return text
    }

    // attributesOfItem reads a symbolic link itself, which has 0755. The file behind the link has the
    // permissions that count.
    static func permissions(of file: String) -> Int {
        let target = URL(filePath: file).resolvingSymlinksInPath().path(percentEncoded: false)
        return (try? FileManager.default.attributesOfItem(atPath: target))?[.posixPermissions] as? Int ?? 0o600
    }

    func configuration(of site: Site, folder: String) async throws -> LaravelConfiguration {
        let installed = await installer.installedRuntimes()
        let php = try await phpCommand(installedPHP(site.php, in: installed))

        return try await ConfigurationProbe(php: URL(filePath: php.executable), environment: php.environment)
            .run(root: URL(filePath: folder, directoryHint: .isDirectory))
    }

    func envPlan(workspace: String, site: Site, mainFolder: String, workspaceFolder: String) async throws -> WorkspaceEnvPlan {
        let probed = try await configuration(of: site, folder: mainFolder)

        return try await envPlan(workspace: workspace, configuration: probed, mainFolder: mainFolder, workspaceFolder: workspaceFolder)
    }

    // servers holds the servers of the workspace, for the check of a worktree. Its .env names these
    // ports, and a connection on such a port is on a Nexus instance too. A port counts only for the
    // kind of its server. All connections of a default Laravel application read DB_PORT, and a MySQL
    // client that connects to PostgreSQL waits until the probe stops.
    private func envPlan(workspace: String, configuration: LaravelConfiguration, mainFolder: String, workspaceFolder: String, realMainFolder: String? = nil, servers: [(tools: DatabaseTools, mainPort: Int, port: Int)] = [], ownKeys: [String: String] = [:]) async throws -> WorkspaceEnvPlan {
        WorkspaceEnvPlan(configuration: configuration, request: try await workspaceEnvRequest(
            workspace: workspace,
            mainFolder: mainFolder,
            workspaceFolder: workspaceFolder,
            realMainFolder: realMainFolder,
            servers: servers,
            ownKeys: ownKeys
        ))
    }

    // A URL keeps its user, its password, its database and its query. Only the host and the port
    // change (D67). A URL that names a server of the workspace already stays, because a workspace
    // keeps its ports. A key that the .env does not have gets the URL of the configuration. A URL
    // that Nexus cannot change gives Not isolated, for example a URL with ${DB_HOST} in the .env.
    static func serverURLValues(of plan: WorkspaceEnvPlan, in text: String, servers: [(tools: DatabaseTools, mainPort: Int, port: Int)]) -> (values: [String: String], problems: [String]) {
        let values = EnvFile.values(in: text)
        let ownPorts = Set(servers.map(\.port))
        var changed: [String: String] = [:]
        var problems: [String] = []

        for key in plan.serverURLKeys.sorted() {
            let value = values[key] ?? plan.serverURLs[key] ?? ""
            let url = ConnectionURL(value).flatMap { $0.isReadable && $0.isLocal ? $0 : nil }

            if let url, let server = servers.first(where: { $0.mainPort == url.port }) {
                changed[key] = ConnectionURL.pointing(value, toPort: server.port)
            } else if let url, ownPorts.contains(url.port) {
                continue
            } else if value.contains("$") {
                problems.append("\(key) builds its URL from other keys, so Nexus cannot change it.")
            } else {
                problems.append("Nexus cannot change the URL in \(key), so this workspace would use the server of the main site.")
            }
        }

        return (changed, problems)
    }

    // The ports of the Nexus instances of each kind, and of the servers of the workspace.
    func workspaceEnvRequest(workspace: String, mainFolder: String, workspaceFolder: String, realMainFolder: String? = nil, servers: [(tools: DatabaseTools, mainPort: Int, port: Int)], ownKeys: [String: String] = [:]) async throws -> WorkspaceEnvRequest {
        let instances = try await databaseAddresses()
        let sockets = Dictionary(instances.map { ($0.port, $0.socket) }) { first, _ in first }
        let redisPorts = Set(try await redisInstances().map(\.port))
        let ports = { (kinds: Set<DatabaseKind>) in
            Set((instances.map { ($0.tools.kind, $0.port) } + servers.map { ($0.tools.kind, $0.port) }).filter { kinds.contains($0.0) }.map(\.1))
        }

        return WorkspaceEnvRequest(
            workspace: workspace,
            mainFolder: mainFolder,
            workspaceFolder: workspaceFolder,
            mysqlPorts: ports([.mysql, .mariadb]),
            postgresqlPorts: ports([.postgresql]),
            mongodbPorts: ports([.mongodb]),
            redisPorts: redisPorts,
            instanceSockets: sockets,
            realMainFolder: realMainFolder,
            smtpPort: try await smtpPort(in: await stateStore.current()),
            ownKeys: ownKeys
        )
    }

    // The main sites use the indexes below 16, the number that Redis has by default. An index with
    // keys is not free. A main site can use it, or a removal could not empty it. A workspace does
    // not keep an index that its main site uses now, or an index with keys on an instance that is
    // new for this workspace. A record without instances comes from before part 8f, so its keys
    // are the keys of the workspace.
    //
    // The choice has two steps (issue #24). redisChoice asks Redis and reads the main sites. It can
    // wait for a start of Redis. redisIndexes then chooses from the state without a wait, in the
    // turn of assignNumbers.
    struct RedisChoice: Sendable {
        let keys: [String]
        let instances: [String]
        let mainIndexes: Set<Int>
        let withKeys: Set<Int>
        // The indexes with keys on an instance that is new for the workspace.
        let withKeysOnNewInstances: Set<Int>
    }

    func redisChoice(for plan: WorkspaceEnvPlan, of workspace: Workspace) async throws -> RedisChoice {
        let instances = try await redisInstances().filter { plan.redisPorts.contains($0.port) }
        let mainIndexes = await redisIndexesOfMainSites().union(plan.mainRedisIndexes)
        var withKeys: Set<Int> = []
        var withKeysOnNewInstances: Set<Int> = []

        for instance in instances {
            try await startForSetup(instance.id)
            let found = try await indexesWithKeys(on: instance)
            withKeys.formUnion(found)

            if !workspace.redisInstances.isEmpty, !workspace.redisInstances.contains(instance.id) {
                withKeysOnNewInstances.formUnion(found)
            }
        }

        return RedisChoice(keys: plan.redisKeys, instances: instances.map(\.id).sorted(), mainIndexes: mainIndexes, withKeys: withKeys, withKeysOnNewInstances: withKeysOnNewInstances)
    }

    func redisIndexes(_ choice: RedisChoice, of workspace: Workspace, state: EngineState) throws -> [String: Int] {
        let taken = Set(state.worktrees.values.flatMap(\.workspaces).flatMap(\.redisIndexes.values))
            .union(choice.mainIndexes)
            .union(choice.withKeys)
            .union(emptyingRedisIndexes.map(\.index))
        let kept = workspace.redisIndexes.filter { !choice.mainIndexes.contains($0.value) && !choice.withKeysOnNewInstances.contains($0.value) }
        let indexes = Self.numbers(for: choice.keys, keeping: kept, from: WorkspaceRedisIndexes.first) { !taken.contains($0) }

        guard indexes.values.allSatisfy({ $0 < WorkspaceRedisIndexes.databaseCount }) else {
            throw RuntimeError.unsupported(WorkspaceRedisIndexes.noneFreeText(used: Self.workspaceIndexes(in: taken).count))
        }

        return indexes
    }

    // A Node.js app needs a port in each workspace (D67).
    static func textsWithPorts(of sites: [Site], preset: [String]) -> [String] {
        let app = sites.contains { $0.kind == .node } ? ["{port:\(NodeAppLaunch.portName)}"] : []
        return sites.flatMap { $0.workspaceKeys ?? [] }.map(\.value) + commands(of: sites) + backgroundCommands(of: sites, preset: preset) + app
    }

    // A workspace keeps a port that its list lost, because its .env can still name that port. Another
    // workspace with that port would then get the connections of this workspace.
    func workspacePorts(for texts: [String], servers: [String] = [], of workspace: Workspace, state: EngineState) -> [String: Int] {
        let names = WorkspaceKeys.portNames(in: texts) + servers + workspace.ports.keys.sorted()

        return freePorts(for: names, keeping: workspace.ports, in: state)
    }

    func takenPorts(_ state: EngineState) -> Set<Int> {
        Set(state.ports.values)
            .union(state.appPorts.values)
            .union(state.worktrees.values.flatMap(\.workspaces).flatMap(\.ports.values))
            .union(mainProcessPlans.values.flatMap(\.ports.values))
            .union(mainDevServerPlans.values.flatMap(\.ports.values))
            .union(state.databaseRemovals.map(\.server.port))
            .union(state.shares.filter(\.state.isActive).flatMap { [$0.port] + ($0.metricsPort.map { [$0] } ?? []) })
            .union(state.ownDomain.map { [$0.metricsPort] } ?? [])
            .union(ownDomainTunnel.map { Set($0.rules.values) } ?? [])
    }

    // A new name gets a port that no record of Nexus holds and that no program on this Mac uses.
    func freePorts(for names: [String], keeping kept: [String: Int], from first: Int = NexusEngine.firstWorkspacePort, in state: EngineState) -> [String: Int] {
        let taken = takenPorts(state)

        return Self.numbers(for: names, keeping: kept, from: first) { !taken.contains($0) && portIsFree($0) }
    }

    // Each name keeps its number. A new name gets the lowest free number.
    static func numbers(for names: [String], keeping kept: [String: Int], from first: Int, isFree: (Int) -> Bool) -> [String: Int] {
        var numbers = kept.filter { names.contains($0.key) }
        var number = first

        for name in names where numbers[name] == nil {
            while !isFree(number) {
                number += 1
            }

            numbers[name] = number
            number += 1
        }

        return numbers
    }

    // What the .env of each workspace of this site gets, with {workspace} in the values.
    func workspaceEnvPreview(host: String) async throws -> [WorkspaceEnvKey] {
        let state = await stateStore.current()
        let resolved = resolvedSites(state).map(\.site)

        guard let site = resolved.first(where: { $0.host == host }) else {
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        let key = ProjectFolder.workspaceKey(of: site)
        let sites = resolved.filter { ProjectFolder.workspaceKey(of: $0) == key }

        if site.kind == .node {
            return try await nodeEnvPreview(of: site, sites: sites, tld: state.tld)
        }

        guard site.kind == .php, let main = LaravelProject.root(containing: URL(filePath: ProjectFolder.projectFolder(of: site), directoryHint: .isDirectory)) else {
            return []
        }

        let mainFolder = RealPath.of(main)
        let probed = try await shownConfiguration(of: site, folder: mainFolder)
        let plan = try await envPlan(workspace: WorkspaceKeys.workspacePlaceholder, configuration: probed, mainFolder: mainFolder, workspaceFolder: "{worktree}")
        let hosts = Workspace.hostPairs(of: sites, workspace: WorkspaceKeys.workspacePlaceholder, tld: state.tld).map { HostRewrite(from: $0.from, to: $0.to) }
        let text = try Self.envText(of: "\(mainFolder)/.env")
        let own = sites.flatMap { $0.workspaceKeys ?? [] }
        let ownNames = Set(own.map(\.key))
        let preset = await presetCommands(probed, in: mainFolder)
        let hasReverbPort = WorkspaceKeys.portNames(in: Self.textsWithPorts(of: sites, preset: preset)).contains("reverb")
        let reverbKeys = hasReverbPort ? plan.reverbPortKeys : []
        var seen = plan.isolatingKeys.union(reverbKeys)
        let changes = EnvRewrite.hostChanges(in: text, hosts: hosts)
            .filter { seen.insert($0.key).inserted }
            .map { WorkspaceEnvKey(key: $0.key, value: $0.value) }
        let fromNexus = changes
            + plan.keys.sorted { $0.key < $1.key }.map { WorkspaceEnvKey(key: $0.key, value: $0.value) }
            + plan.mailKeys.sorted { $0.key < $1.key }.map { WorkspaceEnvKey(key: $0.key, value: $0.value) }
            + plan.serverPortKeys.values.joined().sorted().map { WorkspaceEnvKey(key: $0, value: "the port of the database server of the workspace") }
            + plan.serverURLKeys.sorted().map { WorkspaceEnvKey(key: $0, value: "the URL with the database server of the workspace") }
            + plan.redisKeys.map { WorkspaceEnvKey(key: $0, value: "a free Redis index") }
            + reverbKeys.map { WorkspaceEnvKey(key: $0, value: "{port:reverb}") }

        return fromNexus.filter { !ownNames.contains($0.key) } + own
    }
}
