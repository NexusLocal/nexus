import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces

struct DatabaseRemovalProblem {
    let reason: String
    let nextTry: ContinuousClock.Instant
}

private struct RemovalTarget {
    let key: String
    let repository: String
    let git: URL
}

// The end of a workspace (D53). The state names each server that must go, so a stop of nexusd loses
// none. A dump can take minutes, so this work runs next to the watch of the worktrees. A clone
// without a complete dump stays. Nexus tries it again after an hour and at the next start of nexusd.
extension NexusEngine {
    private static let removalRetryWait: Duration = .seconds(3600)
    private static let workspaceRemovalWait: Duration = .seconds(300)
    private static let dumpExtensions = DatabaseKind.allCases.map { ".\($0.dumpExtension)" }

    // D53: Nexus removes a workspace only when git no longer lists the worktree. So this request asks
    // git. git also refuses a worktree with changes. Those are the work of the user. The answer comes
    // after the dump. So a script can go on with the trash.
    func removeWorkspace(host: String, name: String, force: Bool) async throws -> String {
        let target = try await removalTarget(host: host)

        guard let workspace = await record(name, key: target.key) else {
            throw RuntimeError.unsupported("\(host) has no workspace \(name).")
        }

        let earlierDumps = Set(dumps().map(\.name))
        let warnings = try await removeWorktree(of: workspace, in: target, force: force)
        let (records, staying) = await waitUntilGone([workspace], key: target.key)

        endRemovalsByNexus(of: [workspace])

        guard staying.isEmpty, let last = records.first else {
            return (warnings + [WorkspaceRemovalText.removedLater(name)]).joined(separator: "\n")
        }

        await startDatabaseRemovals().value

        let removals = last.databaseRemovals(site: target.key, writesDump: await stateStore.current().workspaceSettings.dumpsBeforeRemoval)
        let dumpNames = removals.flatMap { removal in
            removal.databases.map { "-\(removal.server.instance)-\(Workspace.databaseName($0, workspace: name))." }
        }
        let newDumps = dumps().map(\.name).filter { dump in
            !earlierDumps.contains(dump) && dumpNames.contains(where: dump.contains)
        }
        let answer = (warnings + ["The workspace \(name) is removed."] + newDumps.map { "The trash keeps \($0)." }).joined(separator: "\n")

        // The workspace is gone, but a script must not count on a dump that does not exist.
        if let problem = databaseRemovalProblem(ofSite: target.key, in: await stateStore.current(), of: Set(removals.map(\.server.folder))) {
            throw RuntimeError.unsupported("\(answer)\n\(problem)")
        }

        return answer
    }

    // The removal of the app (group 3, 3a and 3b). It answers when git removed the worktrees and the
    // records are gone. The dumps come after the answer (owner, 2026-11-15: questions 7 and 14). They
    // show in the activity list. The app never sends --force (owner, 2026-11-15). git removes the
    // worktrees one after the other.
    func removeWorkspaces(host: String, names: [String]) async throws -> WorkspaceRemovals {
        let target = try await removalTarget(host: host)
        var removed: [String] = []
        var kept: [KeptWorkspace] = []
        var warnings: [String] = []
        var going: [Workspace] = []

        for name in Self.distinct(names) {
            guard let workspace = await record(name, key: target.key) else {
                removed.append(name)
                continue
            }

            do {
                warnings += try await removeWorktree(of: workspace, in: target, force: false).map { "\(name): \($0)" }
                going.append(workspace)
            } catch {
                kept.append(KeptWorkspace(name: name, reason: ErrorText.plain(error)))
            }
        }

        let staying = await waitUntilGone(going, key: target.key).staying

        endRemovalsByNexus(of: going)
        removed += going.map(\.name)
        warnings += staying.map(WorkspaceRemovalText.removedLater)

        // reconcileWorkspaces started the run already. This call only makes sure of it.
        _ = startDatabaseRemovals()

        return WorkspaceRemovals(removed: removed, kept: kept, warnings: warnings)
    }

    private func removalTarget(host: String) async throws -> RemovalTarget {
        let state = await stateStore.current()

        guard let site = resolvedSites(state).first(where: { $0.site.hosts.contains(host) })?.site else {
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        guard let repository = ProjectFolder.repository(of: site) else {
            throw RuntimeError.unsupported("\(host) has no git repository. So git cannot remove its worktrees.")
        }

        guard let git = await GitTool.executable() else {
            throw RuntimeError.unsupported(GitTool.missing)
        }

        return RemovalTarget(key: ProjectFolder.workspaceKey(of: site), repository: repository.root, git: git)
    }

    func record(_ name: String, key: String) async -> Workspace? {
        await stateStore.current().worktrees[key]?.workspaces.first { $0.name == name }
    }

    // The refusal of git before git runs (group 3, 3a). A command such as php artisan queue:clear
    // must not run in a workspace that stays. A setup of such a workspace must not stop either. So
    // the removal asks this first. git keeps a locked worktree also with one --force.
    static func removalRefusal(of workspace: Workspace, git: URL, force: Bool) async -> String? {
        if let reason = WorktreeList.lockReason(ofWorktree: workspace.worktree) {
            return WorkspaceRemovalText.locked(workspace.name, reason: reason)
        }

        // git removes only the admin folder of a worktree whose folder is gone.
        guard !force, FileManager.default.fileExists(atPath: workspace.worktree) else {
            return nil
        }

        async let changes = try? GitTool.changeCount(in: workspace.worktree, git: git)
        async let submodules = GitTool.hasSubmodules(worktree: workspace.worktree, git: git)

        if let count = await changes, count > 0 {
            return WorkspaceRemovalText.changes(workspace.name)
        }

        guard await submodules else {
            return nil
        }

        return WorkspaceRemovalText.submodules(workspace.name)
    }

    // A refusal throws its text, and the workspace stays. Returns the warnings of the commands before
    // removal. A known refusal of git writes no entry to errors.log. git worktree remove runs git
    // status in the worktree. Without noOptionalLocks that run can write the index, and a workspace
    // that git refuses then gets a new last activity.
    //
    // A write in the worktree while git deletes it makes git stop with "Directory not empty". git
    // then still removes its admin folder. Nothing would remove the rest of the folder (issue #12).
    // So the setup and the programs of the worktree stop before git starts. The check of git comes
    // first, because a worktree that git refuses keeps its setup. A removal that fails later gives
    // the workspace its programs and its setup back. The caller ends the mark of a removal that
    // works when the record is gone.
    private func removeWorktree(of workspace: Workspace, in target: RemovalTarget, force: Bool) async throws -> [String] {
        if let refusal = await Self.removalRefusal(of: workspace, git: target.git, force: force) {
            throw RuntimeError.unsupported(refusal)
        }

        removalsByNexus.insert(workspace.worktree)
        var gitRemovedIt = false

        defer {
            if !gitRemovedIt {
                endRemovalsByNexus(of: [workspace])
            }
        }

        await endWork(in: workspace.worktree, cause: "Nexus removes the worktree")

        guard await setupEnded(in: workspace.worktree) else {
            throw RuntimeError.unsupported("The setup of the workspace \(workspace.name) did not stop in \(Int(Self.setupStopWait.timeInterval)) seconds. So the workspace stays. Try again.")
        }

        var warnings = await runRemovalCommands(of: workspace, key: target.key)
        let arguments = ["-C", target.repository, "worktree", "remove"] + (force ? ["--force"] : []) + [workspace.worktree]

        do {
            _ = try await CommandRunner.run(Command(executable: target.git, arguments: arguments, environment: GitTool.noOptionalLocks))
        } catch let failure as CommandError {
            guard case .failed(_, _, let output) = failure else {
                throw RuntimeError.unsupported("git did not remove the worktree of \(workspace.name). So the workspace stays. \(failure)")
            }

            if let refusal = WorkspaceRemovalText.refusal(ofGit: output, workspace: workspace.name) {
                throw RuntimeError.unsupported(refusal)
            }

            guard try await WorktreeList.read(repository: target.repository, git: target.git).contains(where: { $0.path == workspace.worktree }) == false else {
                throw RuntimeError.unsupported("git did not remove the worktree of \(workspace.name). So the workspace stays. \(failure)")
            }

            warnings.append(await removeRest(of: workspace, in: target, gitOutput: output))
        }

        gitRemovedIt = true
        return warnings
    }

    private func endRemovalsByNexus(of workspaces: [Workspace]) {
        removalsByNexus.subtract(workspaces.map(\.worktree))
        _ = syncBackgroundProcesses()
        startWorkspaceSetups()
    }

    private static let setupStopWait: Duration = .seconds(60)

    private func setupEnded(in worktree: String) async -> Bool {
        let deadline = ContinuousClock.now + Self.setupStopWait

        while runningSetups[worktree] != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }

        return runningSetups[worktree] == nil
    }

    // git stopped its delete but removed its admin folder. So the folder is no worktree any more. It
    // holds only what git had to delete.
    private func removeRest(of workspace: Workspace, in target: RemovalTarget, gitOutput: String) async -> String {
        let folder = workspace.worktree
        let stop = WorkspaceRemovalText.gitStop(gitOutput, workspace: workspace.name)

        guard !RealPath.contains(folder, target.repository) else {
            return "\(stop) Nexus keeps the folder \(folder), because it holds the repository."
        }

        do {
            try await Task.detached { try Self.removeFolder(folder) }.value
            return "\(stop) Nexus removed the rest of the folder."
        } catch {
            return "\(stop) Nexus cannot remove the rest of the folder \(folder): \(ErrorText.plain(error)) Remove it yourself."
        }
    }

    // A folder without write permission keeps its files, for example the module cache of Go. So a
    // second try gives the owner that permission on each folder.
    static func removeFolder(_ folder: String) throws {
        let manager = FileManager.default

        guard (try? manager.removeItem(atPath: folder)) == nil, manager.fileExists(atPath: folder) else {
            return
        }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let allowWrites = { (path: String) in
            let permissions = (try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? Int ?? 0o700
            try? manager.setAttributes([.posixPermissions: permissions | 0o700], ofItemAtPath: path)
        }

        allowWrites(folder)

        let items = manager.enumerator(at: URL(filePath: folder, directoryHint: .isDirectory), includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })

        while let item = items?.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: keys)

            if values?.isDirectory == true, values?.isSymbolicLink != true {
                allowWrites(item.path(percentEncoded: false))
            }
        }

        try manager.removeItem(atPath: folder)
    }

    // A check that runs now gets one more run. That check can wait for the checks of other
    // workspaces. So this request waits until the record is gone. A setup can start a clone while
    // git runs. So the last record names the servers and not the first one. Returns the last record
    // of each workspace and the names whose record stays after the wait.
    private func waitUntilGone(_ workspaces: [Workspace], key: String) async -> (last: [Workspace], staying: [String]) {
        let deadline = ContinuousClock.now + Self.workspaceRemovalWait
        var last = workspaces

        func listed() async -> [Workspace] {
            let records = await stateStore.current().worktrees[key]?.workspaces ?? []
            return records.filter { record in workspaces.contains { $0.name == record.name && $0.worktree == record.worktree } }
        }

        var current = await listed()

        while !watchingStopped, ContinuousClock.now < deadline, !current.isEmpty {
            last = last.map { old in current.first { $0.name == old.name } ?? old }
            await reconcileWorkspaces()
            try? await Task.sleep(for: .milliseconds(50))
            current = await listed()
        }

        return (last, current.map(\.name))
    }

    // A request during a run gives one more pass, because the run can have passed the removal that
    // this request waits for.
    func startDatabaseRemovals() -> Task<Void, Never> {
        if let running = databaseRemovalRun {
            databaseRemovalsAgain = true
            return running
        }

        let run = Task { await runDatabaseRemovals() }
        databaseRemovalRun = run
        return run
    }

    private func runDatabaseRemovals() async {
        var dumpDays: Int

        repeat {
            databaseRemovalsAgain = false

            while !watchingStopped, let next = await nextDatabaseRemoval() {
                let folder = next.server.folder

                do {
                    if let dumps = try await remove(next) {
                        activity?.write("workspace", Self.removalText(of: next, dumps: dumps))
                    }

                    try await stateStore.update { $0.databaseRemovals.removeAll { $0.server.folder == folder } }
                    databaseRemovalProblems[folder] = nil
                } catch {
                    let reason = ErrorText.plain(error)

                    databaseRemovalProblems[folder] = DatabaseRemovalProblem(reason: reason, nextTry: .now + Self.removalRetryWait)
                    writeToLog(of: next.server.instance, "Nexus did not remove the server of the workspace \(next.workspace). \(error)\n")
                    activity?.write("workspace", Self.removalFailureText(of: next, reason: reason))
                }

                publishSites()
            }

            // A save that fails can remove an entry and still give a problem. A problem without an
            // entry would give a new run at once, and that run would change nothing.
            let state = await stateStore.current()

            dumpDays = state.workspaceSettings.dumpDays
            databaseRemovalProblems = databaseRemovalProblems.filter { problem in
                state.databaseRemovals.contains { $0.server.folder == problem.key }
            }
        } while databaseRemovalsAgain && !watchingStopped

        databaseRemovalRun = nil
        removeOldDumps(after: dumpDays)
        scheduleDatabaseRemovalRetry()
    }

    static func removalText(of removal: DatabaseRemoval, dumps: [String]) -> String {
        let server = "Nexus removed the database server \(removal.server.instance) of the workspace \(removal.workspace)"
        let files = dumps.sorted()

        guard !files.isEmpty else {
            return "\(server): no dump."
        }

        return files.count == 1
            ? "\(server): dump \(files[0])"
            : "\(server): dumps \(files.joined(separator: ", "))"
    }

    static func removalFailureText(of removal: DatabaseRemoval, reason: String) -> String {
        "Nexus did not remove the database server \(removal.server.instance) of the removed workspace \(removal.workspace). \(reason) Nexus tries again in an hour."
    }

    private func nextDatabaseRemoval() async -> DatabaseRemoval? {
        await stateStore.current().databaseRemovals.first { removal in
            databaseRemovalProblems[removal.server.folder].map { $0.nextTry <= .now } ?? true
        }
    }

    // Nothing else starts a run when the worktrees do not change.
    private func scheduleDatabaseRemovalRetry() {
        databaseRemovalRetry?.cancel()
        databaseRemovalRetry = nil

        guard !watchingStopped, let nextTry = databaseRemovalProblems.values.map(\.nextTry).min() else {
            return
        }

        databaseRemovalRetry = Task { [weak self] in
            guard (try? await Task.sleep(until: nextTry, clock: .continuous)) != nil else {
                return
            }

            _ = await self?.startDatabaseRemovals()
        }
    }

    // A setup can still clone for this record, and a folder that comes after this step would stay for
    // ever. The server stops before its clone goes. Returns the dump files of the removal, or nil
    // when no clone was there. Only the record then goes.
    private func remove(_ removal: DatabaseRemoval) async throws -> [String]? {
        let server = removal.server

        // An update can replace the package, so this check comes before the check of the package.
        guard !updatingServices.contains(server.instance) else {
            throw RuntimeError.unsupported("Nexus updates \(server.instance) now.")
        }

        while cloningServers.contains(server.folder) {
            markSetupsOutdated { $0.key == removal.site && $0.name == removal.workspace }
            try? await Task.sleep(for: .milliseconds(100))
        }

        guard Self.hasClone(server) else {
            return nil
        }

        let dumps = removal.keepsDump && FileManager.default.fileExists(atPath: server.folder) ? try await writeDumps(of: removal) : []

        removingServers.insert(server.folder)
        defer { removingServers.remove(server.folder) }

        await syncBackgroundProcesses().value
        try await Self.removeClone(of: server)
        return dumps
    }

    // Returns the dump files of the earlier runs and of this run.
    private func writeDumps(of removal: DatabaseRemoval) async throws -> [String] {
        let server = removal.server
        let missing = removal.databases.filter { !hasDump(of: $0, in: removal) }
        var files = removal.databases.filter { hasDump(of: $0, in: removal) }.compactMap { removal.dumps[$0] }

        guard !missing.isEmpty else {
            return files
        }

        guard let tools = await databaseRuntime(server.instance) else {
            throw RuntimeError.unsupported("\(server.instance) is not installed, so Nexus cannot make a dump. Install it again.")
        }

        await syncBackgroundProcesses().value
        try await waitForServer(tools, port: server.port)

        guard tools.kind != .mongodb else {
            let address = MongoDBAddress(tools: tools, name: "the server of the workspace \(removal.workspace) (\(server.instance))", port: server.port, account: server.account)
            let existing = Set(try await withMongoDB(at: address) { try await $0.databases() }.map(\.name))

            for database in missing where existing.contains(database) {
                let file = try await writeMongoDBDump(of: database, as: Workspace.databaseName(database, workspace: removal.workspace), at: address, instance: server.instance, workspace: removal.workspace)
                files.append(await recordDump(file, of: database, server: server))
            }

            return files
        }

        let (client, work) = try serverClient(tools, server)
        defer { try? FileManager.default.removeItem(at: work) }

        let copier = DatabaseCopier(tools: tools, source: client.endpoint, target: client.endpoint, work: work, command: try? dumpFilterCommand())

        try copier.prepare()

        for database in missing {
            let name = try DatabaseName.validated(database)

            guard try await copier.exists(name) else {
                continue
            }

            let file = try await writeDump(of: name, as: Workspace.databaseName(database, workspace: removal.workspace), with: copier, instance: server.instance, kind: tools.kind, workspace: removal.workspace)
            files.append(await recordDump(file, of: database, server: server))
        }

        return files
    }

    // A save that fails costs only a second dump after a stop of nexusd.
    private func recordDump(_ file: URL, of database: String, server: WorkspaceDatabaseServer) async -> String {
        let path = file.path(percentEncoded: false)

        try? await stateStore.update { state in
            for index in state.databaseRemovals.indices where state.databaseRemovals[index].server.folder == server.folder {
                state.databaseRemovals[index].dumps[database] = path
            }
        }

        return path
    }

    // The trash can have removed an earlier dump before a retry.
    private func hasDump(of database: String, in removal: DatabaseRemoval) -> Bool {
        removal.dumps[database].map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    func writeDump(of name: String, as fileName: String, with copier: DatabaseCopier, instance: String, kind: DatabaseKind, workspace: String? = nil) async throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"

        let file = Self.freeFile(named: "\(formatter.string(from: .now))-\(instance)-\(fileName)", extension: kind.dumpExtension, in: paths.trash)

        try FileManager.default.createDirectory(at: paths.trash, withIntermediateDirectories: true)

        try await runTask(.dumpDatabase(name: name, instance: instance, workspace: workspace), stopped: { "The dump of \(name) stopped. \(instance) keeps the database." }) { progress in
            let estimating = copier.estimate(name, into: progress)
            defer { estimating.cancel() }

            try await copier.dump(name, to: file, progress: progress)
        }

        return file
    }

    // Two dumps of one database in the same second get the same time in their name, for example two
    // imports with a replace. The second one then gets -2.
    static func freeFile(named name: String, extension fileExtension: String, in folder: URL) -> URL {
        let taken = { (url: URL) in
            [url, url.deletingLastPathComponent().appending(path: "\(url.lastPathComponent).partial")].contains { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        }

        var file = folder.appending(path: "\(name).\(fileExtension)", directoryHint: .notDirectory)
        var number = 2

        while taken(file) {
            file = folder.appending(path: "\(name)-\(number).\(fileExtension)", directoryHint: .notDirectory)
            number += 1
        }

        return file
    }

    // A stop of nexusd also stops the database of a running dump.
    func stopDumps() {
        databaseRemovalRetry?.cancel()
        trashCheck?.cancel()

        for task in runningTasks.values {
            if case .dumpDatabase = task.work {
                task.cancel()
            }
        }
    }

    func databaseRemovalProblem(ofSite site: String, in state: EngineState, of folders: Set<String>? = nil) -> String? {
        let removals = state.databaseRemovals.filter { $0.site == site && folders?.contains($0.server.folder) != false }
        let problems = removals.compactMap { removal in
            databaseRemovalProblems[removal.server.folder].map { Self.removalFailureText(of: removal, reason: $0.reason) }
        }

        return problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    // Each host that no site and no workspace has now. This also covers a removed site, because this
    // check does not need the record of a site. The first check of a start of nexusd only reads the
    // hosts. So a file from before that start stays. A parked folder on a disk that is not connected
    // lists no sites, and its hosts come back with that disk.
    func removeFilesOfGoneHosts() async {
        let state = await stateStore.current()

        guard state.parked.allSatisfy({ FileManager.default.fileExists(atPath: $0.folder.path(percentEncoded: false)) }) else {
            return
        }

        let resolved = resolvedSites(state).map(\.site)
        let hosts = Set((resolved + workspaceSites(state, resolved: resolved).sites).flatMap(\.hosts))
        let gone = knownHosts.map { $0.subtracting(hosts) } ?? []

        knownHosts = hosts

        for host in gone {
            let files = [
                paths.log("workspace-\(host)"),
                paths.log(Self.removalLog(of: host)),
                paths.log("main-\(host)"),
                paths.siteLog(host),
                paths.certs.appending(path: "\(host).crt"),
                paths.certs.appending(path: "\(host).key"),
            ]

            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    func dumps() -> [DatabaseDump] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: paths.trash, includingPropertiesForKeys: keys)) ?? []

        return files
            .filter { file in Self.dumpExtensions.contains { file.lastPathComponent.hasSuffix($0) } }
            .compactMap { file in
                guard let values = try? file.resourceValues(forKeys: Set(keys)), let date = values.contentModificationDate else {
                    return nil
                }

                return DatabaseDump(name: file.lastPathComponent, path: file.path(percentEncoded: false), bytes: Int64(values.fileSize ?? 0), date: date)
            }
            .sorted { $0.date > $1.date }
    }

    // A Mac can run for weeks without a change in Nexus, and the trash can hold gigabytes.
    func startTrashChecks() {
        guard trashCheck == nil else {
            return
        }

        trashCheck = Task { [weak self, wait = trashCheckWait] in
            while (try? await Task.sleep(for: wait)) != nil, let engine = self {
                await engine.checkTrash()
            }
        }
    }

    private func checkTrash() async {
        removeOldDumps(after: await stateStore.current().workspaceSettings.dumpDays)
    }

    func removeOldDumps(after days: Int) {
        let limit = Date.now.addingTimeInterval(-Double(days) * 86_400)

        for dump in dumps() where dump.date < limit {
            try? FileManager.default.removeItem(atPath: dump.path)
        }

        // A crash during a dump leaves this file.
        guard databaseRemovalRun == nil else {
            return
        }

        let files = (try? FileManager.default.contentsOfDirectory(at: paths.trash, includingPropertiesForKeys: nil)) ?? []

        files.filter { $0.lastPathComponent.hasSuffix(".partial") }.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    func emptyTrash() throws -> String {
        let all = dumps()

        for dump in all {
            try FileManager.default.removeItem(atPath: dump.path)
        }

        return all.isEmpty ? "The trash is empty." : "Nexus removed \(Count.text(all.count, "dump")) from the trash."
    }

    func setWorkspaceSettings(_ settings: WorkspaceSettings) async throws -> String {
        guard settings.dumpDays >= 1 else {
            throw RuntimeError.unsupported("The trash keeps a dump for at least 1 day.")
        }

        guard settings.oldAfterDays >= OldWorkspaces.minimumDays else {
            throw RuntimeError.unsupported(OldWorkspaces.tooFewDaysText)
        }

        guard settings.notifyOldEvery >= 1 else {
            throw RuntimeError.unsupported("Nexus notifies again after at least 1 day.")
        }

        guard settings.newWorkspaceDatabases != .dump else {
            throw RuntimeError.unsupported("Only a site has a dump file. Choose it on the Site screen, or with: nexus site edit <host> --workspace-databases dump --workspace-dump <file>")
        }

        let removedMergedAfter = await stateStore.current().workspaceSettings.removeMergedAfter

        try await stateStore.update { $0.workspaceSettings = settings }
        removeOldDumps(after: settings.dumpDays)

        // The app showed the workspaces that go with a new choice of "Remove". The user confirmed
        // them (issue #23). So the removal does not wait for the next check or for the wait after a
        // start of nexusd.
        if settings.removeMergedAfter != removedMergedAfter, settings.removeMergedAfter != .never {
            Task { await self.checkMergedWorkspaces(confirmed: true) }
        }

        // The Site screen shows the value of this setting for each site on Default. It also counts
        // the old workspaces with "Old after".
        publishSites()
        return "The settings of the workspaces are changed."
    }

    func restoreDump(_ file: String, instance: String, name: String) async throws -> String {
        guard let tools = await databaseRuntime(instance) else {
            throw RuntimeError.unsupported("Nexus has no database instance \(instance). See: nexus db list")
        }

        let dump = file.contains("/") ? URL(filePath: file) : paths.trash.appending(path: file)
        let validName = try DatabaseName.validated(name)

        guard FileManager.default.fileExists(atPath: dump.path(percentEncoded: false)) else {
            throw RuntimeError.unsupported("Nexus has no dump \(file). See: nexus db dumps")
        }

        guard dump.lastPathComponent.hasSuffix(".\(tools.kind.dumpExtension)") else {
            throw RuntimeError.unsupported("\(dump.lastPathComponent) is no dump for \(tools.kind.displayName). Use an instance of the kind that made the dump.")
        }

        let target = try reserveCopyTarget(validName, on: instance, for: "restore")
        defer { copyTargets.remove(target) }

        if await supervisor.state(of: instance)?.isActive != true {
            _ = try await serialWeb { try await self.start(instance) }
        }

        guard tools.kind != .mongodb else {
            try await restoreMongoDBDump(dump, as: validName, at: try await mongoDBAddress(of: tools))
            return "\(dump.lastPathComponent) is restored into \(instance) as \(validName)."
        }

        let (_, client, work) = try await runningClient(instance)
        defer { try? FileManager.default.removeItem(at: work) }

        let copier = DatabaseCopier(tools: tools, source: client.endpoint, target: client.endpoint, work: work, command: try? dumpFilterCommand())

        try copier.prepare()

        guard try await !copier.exists(validName) else {
            throw RuntimeError.unsupported("\(instance) has a database \(validName) already. Give the restore another name with --as.")
        }

        let notice = try await copier.restore(dump, as: validName)
        return ["\(dump.lastPathComponent) is restored into \(instance) as \(validName).", notice].compactMap { $0 }.joined(separator: " ")
    }
}
