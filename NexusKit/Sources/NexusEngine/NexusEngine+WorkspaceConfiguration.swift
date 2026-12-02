import Foundation
import NexusCore
import NexusLaravel
import NexusRuntime

// A pull, a checkout or an edit in a worktree gives the application another configuration after its
// setup. The digest of the last setup shows that change, and a new setup then checks the worktree
// (D48). A workspace that is not isolated gets the same new setup, also after a change in the main
// checkout. So a fix in the configuration needs no Retry. A Ready workspace does not react to the main
// checkout, because its application reads the files of its worktree. A record without a digest comes
// from before this check. It gets no new setup, because its background processes must not start
// without a request.
extension NexusEngine {
    // A pull writes more than one file. A setup that starts after the first file checks half a pull.
    private static let configurationWatchLatency: TimeInterval = 1

    // What the probe reads in a worktree, and the files that decide if Nexus can write the .env.
    // countsAutoload: a Ready workspace has vendor/autoload.php. A removal of vendor before a new
    // composer install must not start a setup of that workspace.
    static func configurationDigest(of folder: String, in root: String, countsAutoload: Bool = true) -> String {
        configurationDigest(configurationLines(of: folder, in: root) + (countsAutoload ? missingAutoload(in: folder) : []))
    }

    // The setup writes the .env and its digest before the clone of vendor. A setup that got
    // vendor/autoload.php from its clone checks the worktree with that file. So the arrival of the
    // file is no change. A new setup would only check the same files again (issue #11). Another file
    // that changed after the .env keeps the old digest. So that change still gives a new setup.
    static func digestAfterClone(_ known: String?, of folder: String, in root: String) -> String? {
        let lines = configurationLines(of: folder, in: root)

        guard known == configurationDigest(lines + [missingAutoloadLine]) else {
            return known
        }

        return configurationDigest(lines + missingAutoload(in: folder))
    }

    // The check of a change uses this digest. It is nil when nexusd can read none of the files and
    // folders that are there. Such a digest says nothing about a change. Without this, one lost read
    // access gave each workspace a new setup at once (issue #13). A single file that nexusd cannot
    // read gives an empty value, as before. So a change of the other files still counts.
    static func readableConfigurationDigest(of folder: String, in root: String, countsAutoload: Bool = true) -> String? {
        let read = configurationRead(of: folder, in: root)

        guard read.isReadable else {
            return nil
        }

        return configurationDigest(read.lines + (countsAutoload ? missingAutoload(in: folder) : []))
    }

    private static func configurationLines(of folder: String, in root: String) -> [String] {
        configurationRead(of: folder, in: root).lines
    }

    // A file that is not there gives an empty digest, as before. isReadable is false when nexusd can
    // read no file and no folder that is there.
    private static func configurationRead(of folder: String, in root: String) -> (lines: [String], isReadable: Bool) {
        let fileManager = FileManager.default
        let configFolder = "\(folder)/config"
        var read = 0
        var refused = 0

        // Only a file that nexusd reads counts as read. A folder that it lists does not.
        func readDigest(of file: String, in folder: String) -> String {
            guard let digest = digest(of: file, in: folder) else {
                refused += isThere("\(folder)/\(file)") ? 1 : 0
                return ""
            }

            read += 1
            return digest
        }

        // subpaths(atPath:) gives an empty list for a folder that it cannot read.
        let listedConfig = (try? fileManager.contentsOfDirectory(atPath: configFolder)).flatMap { _ in fileManager.subpaths(atPath: configFolder) }
        let wordPress = wordPressFiles(in: folder)
        refused += listedConfig == nil && isThere(configFolder) ? 1 : 0
        refused += wordPress == nil ? 1 : 0

        let configFiles = (listedConfig ?? []).filter { $0.hasSuffix(".php") }.sorted()
        // The other env files of a Node.js app count only when they are there. So the digest of a
        // Laravel application stays the same as before D67.
        let nodeEnvFiles = NodeEnvFile.names.filter { $0 != ".env" && fileManager.fileExists(atPath: "\(folder)/\($0)") }
        let files = [".env", "artisan", "bootstrap/app.php", "bootstrap/cache/config.php"] + configFiles.map { "config/\($0)" } + nodeEnvFiles + (wordPress ?? [])
        let digests = files.map { file in "\(file) \(readDigest(of: file, in: folder))" }
        let ignoreFiles = foldersWithIgnoreFiles(of: folder, in: root).map { "\($0)/.gitignore \(readDigest(of: ".gitignore", in: $0))" }

        return (digests + ignoreFiles, read > 0 || refused == 0)
    }

    // fileExists(atPath:) is also false when macOS refuses the path. Only "no such file" means that
    // the path is not there (issue #13).
    private static func isThere(_ path: String) -> Bool {
        var status = stat()

        guard stat(path, &status) != 0 else {
            return true
        }

        return errno != ENOENT && errno != ENOTDIR
    }

    private static func configurationDigest(_ lines: [String]) -> String {
        FileChecksum.sha256(of: Data(lines.joined(separator: "\n").utf8))
    }

    private static let missingAutoloadLine = "vendor/autoload.php is missing"

    // A probe without vendor/autoload.php fails. The line counts only while the file is missing. So
    // the digest of a workspace with the file stays the same as before, and the arrival of the file
    // starts a new setup.
    private static func missingAutoload(in folder: String) -> [String] {
        let exists = { (path: String) in FileManager.default.fileExists(atPath: "\(folder)/\(path)") }

        return exists("composer.json") && !exists("vendor/autoload.php") ? [missingAutoloadLine] : []
    }

    // What WordPress reads for a workspace (Phase 4, 3e). wp-config.php can be in the folder of
    // WordPress one level down. These files count only when they are there, as the env files of a
    // Node.js app. .env.local of Bedrock is in the list of a Node.js app already. nil when nexusd
    // cannot list the folder.
    private static func wordPressFiles(in folder: String) -> [String]? {
        guard let listed = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
            return isThere(folder) ? nil : []
        }

        let children = listed.filter { !$0.hasPrefix(".") }.sorted()
        let names = ["wp-config.php", WordPressWorkspaceConfig.includeFile, "wp-content/object-cache.php"]
        let candidates = names + ["web/app/object-cache.php"] + children.flatMap { child in names.map { "\(child)/\($0)" } }

        return candidates.filter { FileManager.default.fileExists(atPath: "\(folder)/\($0)") }
    }

    // FSEvents names the folder of a change. wp-config.php and the object cache of WordPress can be
    // in a folder one level down, in wp-content or in web/app of Bedrock.
    private static func holdsWordPressFiles(_ path: String, of folder: String) -> Bool {
        guard path.hasPrefix("\(folder)/") else {
            return false
        }

        let parts = path.dropFirst(folder.count + 1).split(separator: "/")
        return parts.count == 1 || parts.last == "wp-content" || parts == ["web", "app"]
    }

    // The application can be in a subfolder of its root. git reads the .gitignore of each folder
    // from that root to the application.
    private static func foldersWithIgnoreFiles(of folder: String, in root: String) -> [String] {
        var path = root

        return [root] + folder.dropFirst(root.count).split(separator: "/").map { part in
            path += "/\(part)"
            return path
        }
    }

    // The watch comes first, so a change after the check still reports.
    func checkConfigurations() async {
        await watchConfigurations()
        await startSetupsForChangedConfigurations()
    }

    // A nil list checks each workspace. A worktree that is not there or that lost its .git file says
    // nothing about its files. The same applies to a main checkout that is not there. A setup in a
    // worktree that git removes now would write the files back, and git then stops with "Directory
    // not empty". A setup needs its services, and after "Stop all services" only the user starts
    // them. The start of the services ends with this check, so the change does not get lost. A setup
    // of another workspace can take minutes, and the programs of a changed workspace must not wait
    // for it. So the sync comes here. While a new build of the app waits for the restart of nexusd,
    // the check marks nothing. The new nexusd checks each workspace after its start (issue #13).
    private func startSetupsForChangedConfigurations(in paths: [String]? = nil) async {
        guard !watchingStopped, updateBuild == nil else {
            return
        }

        let state = await stateStore.current()
        lazy var sites = resolvedSites(state).map(\.site)
        var changed: [(key: String, workspace: Workspace)] = []

        for (key, list) in state.worktrees {
            for workspace in list.workspaces where workspace.state != .preparing {
                let isNotIsolated = workspace.state.isNotIsolated

                guard isNotIsolated || paths?.contains(where: { RealPath.contains(workspace.worktree, $0) }) != false,
                      let folders = fileFolders(of: workspace, key: key, sites: sites),
                      FileManager.default.fileExists(atPath: folders.worktree),
                      FileManager.default.fileExists(atPath: "\(workspace.worktree)/.git") else {
                    continue
                }

                let worktreeCheck = Self.configurationCheck(of: folders.worktree, in: workspace.worktree, known: workspace.configurationDigest, paths: paths, countsAutoload: isNotIsolated)
                let checksMain = worktreeCheck.allowsMainCheck && isNotIsolated && FileManager.default.fileExists(atPath: folders.application)
                let mainCheck = checksMain ? Self.configurationCheck(of: folders.application, in: folders.applicationRoot, known: workspace.mainConfigurationDigest, paths: paths) : .notChecked
                let checks = [worktreeCheck, mainCheck]

                guard !checks.contains(.unreadable) else {
                    noteUnreadableConfiguration(of: workspace)
                    continue
                }

                if checks.contains(where: \.readFiles) {
                    unreadableConfigurations.remove(workspace.worktree)
                }

                if checks.contains(.changed), await !worktreeRemovalCheck(workspace.worktree) {
                    changed.append((key, workspace))
                }
            }
        }

        guard !changed.isEmpty, !stoppingAllServices, await !waitsForStoppedServices() else {
            return
        }

        // The checks above wait, and another field of a record can change in that time. Only a setup
        // that ended in that time gives another digest.
        try? await stateStore.update { [changed] state in
            for (key, workspace) in changed {
                let record = state.worktrees[key]?.workspaces.firstIndex { record in
                    record.name == workspace.name
                        && record.worktree == workspace.worktree
                        && record.configurationDigest == workspace.configurationDigest
                        && record.mainConfigurationDigest == workspace.mainConfigurationDigest
                }

                if let record {
                    state.worktrees[key]?.workspaces[record].state = .preparing
                }
            }
        }

        publishSites()
        applySitesSoon()
        startWorkspaceSetups()
        _ = syncBackgroundProcesses()
    }

    // One line for each workspace whose files nexusd cannot read, until a check can read them again.
    private func noteUnreadableConfiguration(of workspace: Workspace) {
        guard unreadableConfigurations.insert(workspace.worktree).inserted else {
            return
        }

        activity?.write("workspace", Self.unreadableConfigurationText(workspace.name))
    }

    static func unreadableConfigurationText(_ name: String) -> String {
        "Nexus cannot read the files of the configuration of the workspace \(name) now. So it does not set up the workspace again. The next change checks it again."
    }

    // notChecked: the check read no file, because the record has no digest or the change was in
    // another folder. unreadable says nothing about a change (issue #13).
    enum ConfigurationCheck: Equatable {
        case notChecked
        case unchanged
        case changed
        case unreadable

        var allowsMainCheck: Bool {
            self == .notChecked || self == .unchanged
        }

        var readFiles: Bool {
            self == .unchanged || self == .changed
        }
    }

    private static func configurationCheck(of folder: String, in root: String, known: String?, paths: [String]?, countsAutoload: Bool = true) -> ConfigurationCheck {
        guard let known else {
            return .notChecked
        }

        if let paths, !paths.contains(where: { holdsConfiguration($0, of: folder, in: root) }) {
            return .notChecked
        }

        guard let current = readableConfigurationDigest(of: folder, in: root, countsAutoload: countsAutoload) else {
            return .unreadable
        }

        return current == known ? .unchanged : .changed
    }

    // FSEvents names the folder of a change. The logs of a worker also report here each second.
    private static func holdsConfiguration(_ path: String, of folder: String, in root: String) -> Bool {
        foldersWithIgnoreFiles(of: folder, in: root).contains(path)
            || ["\(folder)/bootstrap", "\(folder)/bootstrap/cache", "\(folder)/vendor"].contains(path)
            || RealPath.contains("\(folder)/config", path)
            || holdsWordPressFiles(path, of: folder)
    }

    // One watch for all worktrees, also for a worktree without a program. The main checkout has logs
    // and builds of its own. So only a workspace that waits for a fix adds that folder. Two calls can
    // run at the same time. So no wait comes after the state. The last call then has the newest state.
    private func watchConfigurations() async {
        let state = await stateStore.current()
        lazy var sites = resolvedSites(state).map(\.site)
        var watched: Set<String> = []

        for (key, list) in state.worktrees {
            for workspace in list.workspaces where workspace.configurationDigest != nil {
                watched.insert(workspace.worktree)

                if workspace.state.isNotIsolated, let folders = fileFolders(of: workspace, key: key, sites: sites) {
                    watched.insert(folders.applicationRoot)
                }
            }
        }

        guard !watchingStopped, watched != watchedConfigurations else {
            return
        }

        watchedConfigurations = watched

        let folders = watched.map { URL(filePath: $0, directoryHint: .isDirectory) }

        configurationWatcher = FolderWatcher(folders: folders, latency: Self.configurationWatchLatency) { [weak self] changed in
            let paths = changed.map(RealPath.trimmed)

            Task { await self?.startSetupsForChangedConfigurations(in: paths) }
        }
    }
}
