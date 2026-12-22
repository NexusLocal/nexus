import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces

// The files of a workspace (D49, part 8g). A clone uses no extra disk until a file changes. A clone
// that fails or a path that git sees in the worktree gives a warning (D50). A worktree without
// vendor then also gets no check of its configuration, so that workspace is not isolated (D48).
extension NexusEngine {
    // application holds the configuration of the main checkout. applicationRoot is the top folder of
    // its .gitignore files. A repository in the public folder does not hold the application.
    typealias FileFolders = (main: String, worktree: String, repository: String, application: String, applicationRoot: String)

    private struct Installer {
        let lockFile: String
        let folder: String
        let tool: ProjectTool
        let arguments: [String]
        // npm ci removes the folder first. composer install, yarn install and pnpm install use what
        // the folder holds.
        let replacesFolder: Bool
        // The files that the tool writes at the end of each install. Yarn 1 and later versions of
        // Yarn write different files.
        let records: [String]

        var command: String {
            "\(tool.rawValue) \(arguments.first ?? "")"
        }
    }

    // yarn and pnpm run through corepack (decision 25 of group 12). pnpm asks before it removes a
    // node_modules of another layout, and a setup cannot answer.
    private static let installers = [
        Installer(lockFile: "composer.lock", folder: "vendor", tool: .composer, arguments: ["install", "--no-interaction"], replacesFolder: false, records: ["vendor/composer/installed.json"]),
        Installer(lockFile: "pnpm-lock.yaml", folder: "node_modules", tool: .pnpm, arguments: ["install", "--frozen-lockfile", "--config.confirmModulesPurge=false"], replacesFolder: false, records: ["node_modules/.modules.yaml"]),
        Installer(lockFile: "yarn.lock", folder: "node_modules", tool: .yarn, arguments: ["install", "--frozen-lockfile"], replacesFolder: false, records: ["node_modules/.yarn-integrity", "node_modules/.yarn-state.yml"]),
        Installer(lockFile: "package-lock.json", folder: "node_modules", tool: .npm, arguments: ["ci"], replacesFolder: true, records: ["node_modules/.package-lock.json"]),
    ]

    // A project with two lock files for node_modules mostly has an old one that nobody removed. So
    // only the first one in the order of PackageManager.lockFiles gets an install, as for a Node.js
    // app (D67).
    private static func installers(in worktree: String) -> [Installer] {
        let node = installers.first { $0.folder == "node_modules" && FileManager.default.fileExists(atPath: "\(worktree)/\($0.lockFile)") }

        return installers.filter { $0.folder != "node_modules" || $0.lockFile == node?.lockFile }
    }

    struct StartedClone {
        let folders: FileFolders
        let git: URL
        let warnings: Task<[String], Never>
        // The entries that this clone takes. A later clone of the same setup leaves them out.
        var taken: Task<[String], Never>?
    }

    // The clone needs no database. So it runs while the database servers start (issue #11). The
    // installs wait for these servers, because a script of an install can use the database. The
    // setup copies each SQLite file of its plan itself with the changes in its write-ahead file. So
    // the clone leaves out these files and each folder above them. With only, the clone takes only
    // these entries. A clone after an earlier one leaves out the entries of that one.
    func startClone(into workspace: inout Workspace, key: String, installs: Bool, leavingOut files: [String] = [], only: Set<String>? = nil, after earlier: StartedClone? = nil) async -> StartedClone? {
        guard let folders = await fileFolders(of: workspace, key: key), let git = await GitTool.executable() else {
            return nil
        }

        await forgetInstalls(in: folders.worktree, of: &workspace, key: key)

        // A clone of a folder that the install removes costs seconds for nothing. When the install
        // fails, the worktree still gets that clone.
        let replaced = Self.installers(in: folders.worktree).filter { installs && $0.replacesFolder && workspace.state == .preparing && Self.newLockFile(of: $0, in: folders, workspace: workspace) != nil }
        let copiedFiles = files.filter { RealPath.contains(folders.worktree, $0) }.map { String($0.dropFirst(folders.worktree.count + 1)) }
        let leftOut = replaced.map { "\($0.folder)/" } + copiedFiles
        let stops = setupStopCheck(for: workspace.worktree)
        let placed = inPlaceLine(for: workspace)
        let takenEarlier = earlier?.taken
        let queue = installFolderQueue
        let chosen = Task {
            await self.chooseEntries(in: folders, git: git, leavingOut: leftOut + (await takenEarlier?.value ?? []), only: only, stops: stops)
        }
        let warnings = Task {
            let choice = await chosen.value

            return choice.warnings + (await Task.detached { await Self.cloneEntries(choice.entries, in: folders, queue: queue, stops: stops, placed: placed) }.value)
        }

        return StartedClone(folders: folders, git: git, warnings: warnings, taken: Task { await chosen.value.entries })
    }

    // vendor/ and node_modules/ need no plan of the setup (issue #25). So their clone starts first,
    // and an agent or php artisan in the worktree can start sooner. The plan can name a SQLite file
    // in these folders. Its clone then goes, so that the setup copies the file itself.
    func startCloneOfInstallFolders(into workspace: inout Workspace, key: String, installs: Bool) async -> StartedClone? {
        await startClone(into: &workspace, key: key, installs: installs, only: Self.installFolderEntries)
    }

    func removeClonedCopies(of files: [String], madeBy clone: StartedClone?) async {
        let installFolders = Self.installFolderEntries.map { "\(clone?.folders.worktree ?? "")/\(RealPath.trimmed($0))" }

        // The list of the clone can wait for git. So the start waits only for a file that can be
        // in an install folder.
        guard let clone, files.contains(where: { file in installFolders.contains { RealPath.contains($0, file) } }) else {
            return
        }

        let taken = await clone.taken?.value ?? []
        let inTaken = files.filter { file in taken.contains { RealPath.contains("\(clone.folders.worktree)/\(RealPath.trimmed($0))", file) } }

        guard !inTaken.isEmpty else {
            return
        }

        _ = await clone.warnings.value

        for file in inTaken {
            for path in [file, "\(file)-wal", "\(file)-shm"] {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    // The clone of the install folders and the clone of the rest, for the rest of the setup.
    static func joined(_ first: StartedClone?, _ second: StartedClone?) -> StartedClone? {
        guard let first, let second else {
            return first ?? second
        }

        // A path that git does not ignore in the worktree gives its warning in both clones.
        return StartedClone(folders: second.folders, git: second.git, warnings: Task {
            var seen = Set<String>()
            return (await first.warnings.value + second.warnings.value).filter { seen.insert($0).inserted }
        })
    }

    private static let installFolderEntries = Set(installers.map { "\($0.folder)/" })

    // One line in the activity log when the clone of vendor/ or node_modules/ is in place (issue
    // #25). The clone runs outside the actor, so the line gets what it needs now.
    private func inPlaceLine(for workspace: Workspace) -> @Sendable (String, Duration) -> Void {
        let activity = activity
        let name = workspace.name
        let began = runningSetups[workspace.worktree]?.began

        return { folder, took in
            activity?.write("workspace", Self.inPlaceText(folder, workspace: name, afterBegin: began.map { .now - $0 }, took: took))
        }
    }

    func cloneFiles(into workspace: inout Workspace, key: String, started: StartedClone? = nil, installs: Bool = true, beforeInstall: (inout Workspace) async -> Void) async {
        let begun: StartedClone?

        if let started {
            begun = started
        } else {
            begun = await startClone(into: &workspace, key: key, installs: installs)
        }

        guard let fileClone = begun else {
            return
        }

        let folders = fileClone.folders
        let git = fileClone.git
        let installers = Self.installers(in: folders.worktree)
        let stops = setupStopCheck(for: workspace.worktree)
        let owner = Self.restStepOwner(key: key, workspace: workspace.name)
        var warnings = await timed("the wait for the clone of the files", owner: owner) { await fileClone.warnings.value }

        // Another program can write vendor or node_modules of the worktree at the same time, for
        // example a script that copies them and runs composer install. The probe and the install
        // wait until it stops.
        let installFolders = Set(Self.installers.map(\.folder)).sorted().map { "\(folders.worktree)/\($0)" }

        // An install of Nexus itself changes its folder. That change is no write of another program,
        // so the wait leaves it out (issue #24).
        var ownInstalls: [String: Date] = [:]

        for installer in installers where !stops() {
            // The install before this one can give the packages that an earlier probe needed.
            if Self.newLockFile(of: installer, in: folders, workspace: workspace) != nil {
                await timed(Self.quietWaitStep, owner: owner) {
                    await FolderActivity.waitUntilQuiet(installFolders, quiet: workspaceFolderQuiet, after: ownInstalls)
                }
                await beforeInstall(&workspace)
            }

            let installed = await timed("the install in \(installer.folder)/", owner: owner) {
                await install(installer, folders: folders, git: git, workspace: workspace, key: key, runs: installs)
            }

            if installed.ran {
                ownInstalls["\(folders.worktree)/\(installer.folder)"] = .now
            }

            guard let warning = installed.warning else {
                continue
            }

            warnings.append(warning)

            if installer.replacesFolder {
                let placed = inPlaceLine(for: workspace)
                warnings += await timed("the clone of the files after the install", owner: owner) {
                    await clone(in: folders, git: git, stops: stops, placed: placed)
                }
            }
        }

        await timed(Self.quietWaitStep, owner: owner) {
            await FolderActivity.waitUntilQuiet(installFolders, quiet: workspaceFolderQuiet, after: ownInstalls)
        }
        await timed("the wait for vendor/autoload.php", owner: owner) {
            await waitForAutoload(in: folders.worktree, stops: stops)
        }

        workspace.warnings = warnings
    }

    static let quietWaitStep = "the wait until no other program writes in vendor/ or node_modules/"

    // A git hook or a script can run composer install in a new worktree. Then vendor exists before
    // the clone, so Nexus keeps it. Composer resolves and downloads first, and it writes
    // vendor/autoload.php last. The probe needs that file. The wait is five times the quiet time.
    // When the file comes later, the watch of the configurations starts a new setup.
    private func waitForAutoload(in folder: String, stops: () -> Bool) async {
        let exists = { (path: String) in FileManager.default.fileExists(atPath: "\(folder)/\(path)") }

        guard exists("composer.json"), exists("vendor") else {
            return
        }

        let end = ContinuousClock.now + workspaceFolderQuiet * 5

        while !watchingStopped, !stops(), !Task.isCancelled, !exists("vendor/autoload.php"), ContinuousClock.now < end {
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func clone(in folders: FileFolders, git: URL, stops: @escaping @Sendable () -> Bool, placed: @escaping @Sendable (String, Duration) -> Void) async -> [String] {
        let choice = await chooseEntries(in: folders, git: git, leavingOut: [], only: nil, stops: stops)
        let queue = installFolderQueue

        return choice.warnings + (await Task.detached { await Self.cloneEntries(choice.entries, in: folders, queue: queue, stops: stops, placed: placed) }.value)
    }

    // The entries that the clone takes, in the order of the clone. One task outside the actor then
    // clones all entries. A wait for the actor after each entry made a list of hundreds of small
    // files take a minute (issue #10).
    private func chooseEntries(in folders: FileFolders, git: URL, leavingOut leftOut: [String], only: Set<String>?, stops: @Sendable () -> Bool) async -> (entries: [String], warnings: [String]) {
        do {
            return try await entries(in: folders, git: git, leavingOut: leftOut, only: only, chosen: await chosenWorkspaceFiles(mainFolder: folders.main), stops: stops)
        } catch {
            return ([], ["Nexus cannot read which files git ignores: \(ErrorText.plain(error))"])
        }
    }

    // A folder that is gone gets a new clone from the main checkout. That clone does not follow the
    // lock file of the worktree, so the record must not name that lock file.
    private func forgetInstalls(in worktree: String, of workspace: inout Workspace, key: String) async {
        let installed = Self.installers.filter { workspace.installedLockFiles[$0.lockFile] != nil }

        for installer in installed where !FileManager.default.fileExists(atPath: "\(worktree)/\(installer.folder)") {
            workspace.installedLockFiles[installer.lockFile] = nil
            try? await updateRecord(of: workspace.name, key: key) { [lockFile = installer.lockFile] record in
                record.installedLockFiles[lockFile] = nil
            }
        }
    }

    // Each tool writes a record at the end of each install, for example
    // vendor/composer/installed.json. A record newer than the lock file shows an install after the
    // change.
    static func installedAfterLockFile(records: [String], lockFile: String, in worktree: String) -> Bool {
        let date = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: "\(worktree)/\(path)"))?[.modificationDate] as? Date }

        guard let installed = records.compactMap(date).max(), let changed = date(lockFile) else {
            return false
        }

        return installed >= changed
    }

    private static func installedAfterLockFile(_ installer: Installer, in worktree: String) -> Bool {
        installedAfterLockFile(records: installer.records, lockFile: installer.lockFile, in: worktree)
    }

    static func digest(of file: String, in folder: String) -> String? {
        try? FileChecksum.sha256(of: URL(filePath: "\(folder)/\(file)"))
    }

    // The digest of the lock file when the folder does not fit it. The folder fits the lock file of
    // the last install, or else the lock file of the main checkout. So a lock file that goes back
    // to the one of the main checkout needs an install too.
    private static func newLockFile(of installer: Installer, in folders: FileFolders, workspace: Workspace) -> String? {
        let lockFile = installer.lockFile

        guard let digest = digest(of: lockFile, in: folders.worktree),
              digest != workspace.installedLockFiles[lockFile] ?? Self.digest(of: lockFile, in: folders.main) else {
            return nil
        }

        return digest
    }

    // A repository in the public folder does not hold the application above it. git can only list
    // the files of the repository, and the worktree holds only these files.
    func fileFolders(of workspace: Workspace, key: String) async -> FileFolders? {
        fileFolders(of: workspace, key: key, sites: resolvedSites(await stateStore.current()).map(\.site))
    }

    func fileFolders(of workspace: Workspace, key: String, sites: [Site]) -> FileFolders? {
        guard let site = sites.first(where: { ProjectFolder.workspaceKey(of: $0) == key }) else {
            return nil
        }

        let project = URL(filePath: ProjectFolder.projectFolder(of: site), directoryHint: .isDirectory)
        let main = RealPath.of(LaravelProject.root(containing: project) ?? project)
        let worktree = Self.applicationFolder(main, of: site, in: workspace)

        guard let root = ProjectFolder.repository(of: site)?.root else {
            return (main: main, worktree: worktree, repository: main, application: main, applicationRoot: main)
        }

        let holdsApplication = RealPath.contains(root, main)

        return (
            main: holdsApplication ? main : root,
            worktree: worktree,
            repository: root,
            application: main,
            applicationRoot: holdsApplication ? root : main
        )
    }

    // The paths of the sites of the project in this folder of the main checkout. A repository can
    // hold the project in a subfolder, and a site can be on the public folder of the project.
    private func chosenWorkspaceFiles(mainFolder: String) async -> [String] {
        let sites = resolvedSites(await stateStore.current()).map(\.site)
        let own = sites.filter { site in
            let project = ProjectFolder.projectFolder(of: site)
            return RealPath.contains(mainFolder, project) || RealPath.contains(project, mainFolder)
        }

        return Self.distinct(own.flatMap { $0.workspaceFiles ?? [] })
    }

    // A cloned .env file such as .env.testing names the servers of the main site, so tests in the
    // workspace would write to them (owner, 2026-11-09). A key gets the value of the workspace when
    // the file has the value of the main .env, or when the file does not have the key, because the
    // default of the configuration can be the server of the main site. A value of its own, for
    // example DB_DATABASE=:memory:, stays.
    static func chosenEnvKeys(_ keys: [String: String], file: [String: String], main: [String: String]) -> [String: String] {
        keys.filter { key, _ in
            guard let value = file[key] else {
                return true
            }

            return value == main[key]
        }
    }

    func rewriteChosenEnvFiles(_ written: WrittenEnv, in workspace: inout Workspace) async {
        guard let rewrite = written.envRewrite else {
            return
        }

        let main = EnvFile.values(of: URL(filePath: "\(written.mainFolder)/.env"))
        let envFiles = await chosenWorkspaceFiles(mainFolder: written.mainFolder).filter { ($0 as NSString).lastPathComponent.hasPrefix(".env.") }

        for path in envFiles where FileManager.default.fileExists(atPath: "\(written.folder)/\(path)") && !setupStops(in: workspace.worktree) {
            guard (try? await GitTool.ignores(path, in: written.folder, git: written.git)) == true else {
                workspace.warnings.append("git does not ignore \(path) in this worktree, so Nexus does not change its keys.")
                continue
            }

            do {
                let file = "\(written.folder)/\(path)"
                let text = try Self.envText(of: file)
                let keys = Self.chosenEnvKeys(rewrite.keys, file: EnvFile.values(in: text), main: main)

                try Data(EnvRewrite.apply(to: text, hosts: rewrite.hosts, keys: keys).utf8).write(to: URL(filePath: file), options: .atomic)
            } catch {
                workspace.warnings.append("Nexus did not change the keys in \(path) of this worktree: \(ErrorText.plain(error))")
            }
        }
    }

    private func entries(in folders: FileFolders, git: URL, leavingOut leftOut: [String], only: Set<String>?, chosen: [String], stops: @Sendable () -> Bool) async throws -> (entries: [String], warnings: [String]) {
        let exists = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path)) != nil }
        let worktree = folders.worktree
        let ignoredInMain = try await GitTool.ignoredEntries(in: folders.main, git: git)
        let isWordPress = PHPProject.type(of: URL(filePath: folders.application, directoryHint: .isDirectory)).isWordPress
        // A folder that git ignores can hold worktrees, for example .claude/worktrees. A clone of it
        // would copy each worktree. It would also copy the new worktree into itself.
        let worktrees = try await WorktreeList.read(repository: folders.repository, git: git).map(\.path)
        let holdsWorktree = { (entry: String) in
            let path = "\(folders.main)/\(RealPath.trimmed(entry))"
            return worktrees.contains { $0 == path || $0.hasPrefix("\(path)/") }
        }
        let automatic = isWordPress ? WorkspaceFiles.clonableForWordPress(ignoredInMain) : WorkspaceFiles.clonable(ignoredInMain)
        let entries = Self.distinct(automatic + WorkspaceFiles.chosen(ignoredInMain, paths: chosen))
            .filter { entry in only?.contains(entry) ?? true }
            .filter { entry in !exists("\(worktree)/\(entry)") && !leftOut.contains { Self.holds(entry, $0) } && !holdsWorktree(entry) }
        let ignored = try await GitTool.ignored(entries.filter { !Self.isBehindLink($0, in: worktree) }, in: worktree, git: git)
        let warnings = Self.warning(for: entries.filter { !ignored.contains($0) })

        guard !watchingStopped, !stops() else {
            return ([], warnings)
        }

        return (Self.cloneOrder(entries.filter(ignored.contains)), warnings)
    }

    // A path that is left out also leaves out its write-ahead file and each folder above it.
    private static func holds(_ entry: String, _ leftOut: String) -> Bool {
        entry.hasPrefix(leftOut) || (entry.hasSuffix("/") && leftOut.hasPrefix(entry))
    }

    // vendor comes first, because a start script, an agent or php artisan waits for it. Then come
    // the node_modules folders (issue #10 and #11). git lists in the order of the alphabet. So
    // node_modules and public/vendor come before vendor in its list. public/vendor holds the assets
    // of packages. It is no folder of an install. Laravel ignores each file in storage/framework. So
    // git can list hundreds of single files before vendor. Other folders come before single files.
    static func cloneOrder(_ entries: [String]) -> [String] {
        let rank = { (entry: String) in
            guard entry.hasSuffix("/") else {
                return 3
            }

            guard entry != "vendor/" else {
                return 0
            }

            return (RealPath.trimmed(entry) as NSString).lastPathComponent == "node_modules" ? 1 : 2
        }

        return entries.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    // A clone can take long, and git can remove or move the worktree in that time. A clone would
    // make that folder again. A clone during the delete of git also makes git stop (issue #12).
    // Another program can make a path during the clone. Its file or folder stays. The clone of an
    // install folder waits for its turn in the queue of this Mac (issue #25).
    private static func cloneEntries(_ entries: [String], in folders: FileFolders, queue: InstallFolderQueue, stops: @escaping @Sendable () -> Bool, placed: @escaping @Sendable (String, Duration) -> Void) async -> [String] {
        var warnings: [String] = []
        let canClone = { FileManager.default.fileExists(atPath: folders.worktree) && !stops() }

        for entry in entries {
            guard canClone() else {
                return warnings
            }

            let clone = {
                let begin = ContinuousClock.now

                // A removal can come during the wait for the turn.
                guard canClone() else {
                    throw CancellationError()
                }

                try cloneEntry(entry, in: folders, stops: stops) {
                    if installFolderEntries.contains(entry) {
                        placed(entry, .now - begin)
                    }
                }
            }

            do {
                if installFolderEntries.contains(entry) {
                    try await queue.run(rank: entry == "vendor/" ? 0 : 1, clone)
                } else {
                    try clone()
                }
            } catch is CancellationError {
                return warnings
            } catch FileCloneError.targetExists, CocoaError.fileWriteFileExists {
                continue
            } catch {
                warnings.append(ErrorText.plain(error))
            }
        }

        return warnings
    }

    // git stops with an error on a path behind a link, for each path of the command. A branch can
    // have a link where the main checkout has a folder. So only that path must get no clone.
    private static func isBehindLink(_ entry: String, in worktree: String) -> Bool {
        let parent = entry.hasSuffix("/") ? entry : (entry as NSString).deletingLastPathComponent
        var path = worktree

        return parent.split(separator: "/").contains { folder in
            path += "/\(folder)"
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
        }
    }

    private static func warning(for paths: [String]) -> [String] {
        guard let first = paths.first else {
            return []
        }

        return paths.count == 1
            ? ["git does not ignore \(first) in this worktree, so Nexus does not clone it."]
            : ["git does not ignore \(first) and \(paths.count - 1) more paths in this worktree, so Nexus does not clone them."]
    }

    // A clone of a large folder takes a second. git can start to delete the worktree in that time.
    // So the clone checks for a stop again before it moves into the worktree (issue #12).
    private static func cloneEntry(_ entry: String, in folders: FileFolders, stops: @Sendable () -> Bool, placed: () -> Void) throws {
        let path = RealPath.trimmed(entry)
        let source = "\(folders.main)/\(path)"
        let target = "\(folders.worktree)/\(path)"

        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: source) else {
            try FileClone.clone(source, to: target, inPieces: true, preparing: { clone in
                try WorkspaceFiles.repairClone(at: clone, of: path, mainFolder: folders.main, repository: folders.repository)

                guard !stops() else {
                    throw CancellationError()
                }
            }, placed: placed)
            return
        }

        let linkInRepository = String(source.dropFirst(folders.repository.count + 1))

        guard let inWorktree = WorkspaceFiles.linkDestination(destination, of: linkInRepository, repository: folders.repository) else {
            throw RuntimeError.unsupported("\(path) is a link to a folder outside the project, so Nexus does not clone it.")
        }

        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: target, withDestinationPath: inWorktree)
        placed()
    }

    // The clone of vendor or node_modules fits the lock file of the main checkout. The record names
    // the lock file after a run that worked, because a new setup must not run npm ci again. That
    // command removes node_modules first. Composer and npm run the scripts of the project, and a
    // script can use the database of the main site in a workspace that is not isolated (D48).
    private func install(_ installer: Installer, folders: FileFolders, git: URL, workspace: Workspace, key: String, runs: Bool = true) async -> (warning: String?, ran: Bool) {
        var ran = false
        let warning = await installWarning(installer, folders: folders, git: git, workspace: workspace, key: key, runs: runs, ran: &ran)

        return (warning, ran)
    }

    // ran tells that the tool started, also when it failed. Its folder then has changes of Nexus.
    private func installWarning(_ installer: Installer, folders: FileFolders, git: URL, workspace: Workspace, key: String, runs: Bool, ran: inout Bool) async -> String? {
        let lockFile = installer.lockFile

        guard let digest = Self.newLockFile(of: installer, in: folders, workspace: workspace) else {
            return nil
        }

        // A later setup runs no install. An install of the user after the change of the lock file
        // writes the record of the packages, and the setup then counts that install.
        guard runs else {
            if Self.installedAfterLockFile(installer, in: folders.worktree) {
                try? await updateRecord(of: workspace.name, key: key) { record in
                    record.installedLockFiles[lockFile] = digest
                }
                return nil
            }

            return "\(lockFile) changed, so \(installer.folder) can be out of date. Nexus runs no install in a later setup, so run \(installer.command) in the worktree."
        }

        let settings = await stateStore.current().workspaceSettings

        guard installer.tool == .composer ? settings.runsComposerInstall : settings.runsNpmInstall else {
            return "\(installer.folder) does not fit \(lockFile). The install is off in Settings > Workspaces, so run it in the worktree."
        }

        guard workspace.state == .preparing else {
            return "\(installer.folder) does not fit \(lockFile), and Nexus runs no install in a workspace that is not isolated."
        }

        do {
            guard try await GitTool.ignores("\(installer.folder)/", in: folders.worktree, git: git) else {
                return "\(installer.folder) does not fit \(lockFile), and git does not ignore \(installer.folder)/ in this worktree. So Nexus runs no install."
            }

            let tool = try await toolCommand(installer.tool, folder: folders.worktree, inSetup: true)
            let command = Command(
                executable: URL(filePath: tool.executable),
                arguments: tool.arguments + installer.arguments,
                environment: environment(of: tool),
                workingDirectory: URL(filePath: folders.worktree, directoryHint: .isDirectory)
            )

            guard !setupStops(in: workspace.worktree) else {
                return nil
            }

            let isYarn = installer.tool == .yarn

            if isYarn {
                guard await takeYarnInstall(in: workspace.worktree) else {
                    return nil
                }
            }

            defer {
                if isYarn {
                    yarnInstallRuns = false
                }
            }

            ran = true
            _ = try await run(command, in: workspace.worktree)
            try await updateRecord(of: workspace.name, key: key) { record in
                record.installedLockFiles[lockFile] = digest
            }
            return nil
        } catch {
            Self.removeLeftover(of: installer, in: folders.worktree, worktree: workspace.worktree)
            return "\(installer.folder) does not fit \(lockFile), and the install failed: \(ErrorText.plain(error))"
        }
    }

    // The setups of more workspaces run their installs at the same time (issue #24). Each workspace
    // has its own vendor and node_modules, and the tools share only their cache. Two installs at the
    // same time with a new cache worked for Composer, npm and pnpm. Two installs of Yarn 1 both
    // failed with "the file appears to be corrupt". So one install of Yarn runs at a time. A setup
    // that must stop leaves the wait. Returns false then.
    func takeYarnInstall(in worktree: String) async -> Bool {
        while yarnInstallRuns {
            guard !setupStops(in: worktree) else {
                return false
            }

            try? await Task.sleep(for: .milliseconds(200))
        }

        guard !setupStops(in: worktree) else {
            return false
        }

        yarnInstallRuns = true
        return true
    }

    // The .git file of a worktree goes first when git removes it. An install that still ran then
    // makes the folder again, and that folder blocks a new worktree on this path.
    private static func removeLeftover(of installer: Installer, in folder: String, worktree: String) {
        guard !FileManager.default.fileExists(atPath: "\(worktree)/.git") else {
            return
        }

        try? FileManager.default.removeItem(atPath: "\(folder)/\(installer.folder)")

        var path = folder

        while RealPath.contains(worktree, path), rmdir(path) == 0 {
            path = (path as NSString).deletingLastPathComponent
        }
    }
}
