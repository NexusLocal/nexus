import AppKit
import NexusCore
import NexusIPC
import NexusSupervisor

extension SiteItem {
    init(_ info: SiteInfo, group: String?) {
        self.init(
            host: info.hosts.first ?? "",
            aliases: Array(info.hosts.dropFirst()),
            group: group,
            folder: (info.folder as NSString).abbreviatingWithTildeInPath,
            documentRoot: (info.documentRoot as NSString).abbreviatingWithTildeInPath,
            server: info.server.rawValue,
            php: info.php,
            health: info.problem == nil ? .stopped : .failed,
            url: info.url,
            parkedFolder: info.parkedFolder.map { ($0 as NSString).abbreviatingWithTildeInPath },
            problem: info.problem,
            hasOwnSettings: !info.parked,
            nodeSetting: info.nodeSetting,
            projectNode: info.projectNode,
            automaticWorkspaces: info.automaticWorkspaces ?? true,
            workspaces: info.workspaces ?? [],
            workspaceProblem: info.workspaceProblem,
            workspaceKeys: info.workspaceKeys ?? [],
            workspaceCommands: info.workspaceCommands ?? [],
            backgroundCommands: info.backgroundCommands,
            workspaceProcesses: info.workspaceProcesses ?? true,
            mainProcesses: info.mainProcesses ?? false,
            processProblems: info.processProblems ?? [],
            kind: info.kind,
            command: info.command,
            address: info.address,
            projectCommand: info.projectCommand,
            framework: info.framework,
            app: info.app,
            projectType: info.projectType,
            workspaceDatabases: info.workspaceDatabases,
            workspaceSeeders: info.workspaceSeeders ?? false,
            migrationCommand: info.migrationCommand,
            offersEmptyDatabases: info.offersEmptyDatabases,
            documentRootSetting: info.documentRootSetting,
            removalCommands: info.removalCommands ?? [],
            workspaceFiles: info.workspaceFiles ?? [],
            workspaceDump: info.workspaceDump,
            workspaceDumpURLs: info.workspaceDumpURLs ?? [],
            workspaceDumpCheck: info.workspaceDumpCheck,
            workspaceDumpChecking: info.workspaceDumpChecking,
            nginxLines: info.nginxLines ?? [],
            apacheLines: info.apacheLines ?? [],
            share: info.share
        )
    }
}

extension Health {
    // A Node.js app that does not run yet has no state.
    init(_ state: ServiceState?) {
        self = switch state {
        case .running: .running
        case .restarting: .attention
        case .failed: .failed
        case .stopped, nil: .stopped
        }
    }

    // A Node.js app that waits for its first page shows "Starts with the first page", and its dot
    // stays green (owner, 2026-11-15).
    init(app: AppProcessInfo?) {
        self.init(app?.state)

        if self == .stopped, app?.startsWithPage == true {
            self = .running
        }
    }
}

// The terminal apps and code editors that a site can open in (D61). Nexus suggests the first one
// that it finds. Other apps come before the apps of Apple, because a user who installed one
// probably uses it.
enum KnownApps {
    static let terminals = [
        "com.thdxg.macterm", "com.mitchellh.ghostty", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", PortalSession.portalIdentifier, "com.apple.Terminal",
    ]

    static let editors = CodeEditors.bundleIdentifiers

    static func installed(_ bundleIdentifiers: [String]) -> [AppChoice] {
        bundleIdentifiers.compactMap { identifier in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map {
                AppChoice(name: name(of: $0), location: $0)
            }
        }
    }

    static func name(of app: URL) -> String {
        FileManager.default.displayName(atPath: app.path(percentEncoded: false)).replacingOccurrences(of: ".app", with: "")
    }
}

// The sites, the groups and the folders of projects (step 6, part 6e).
extension AppModel {
    var terminalApp: AppChoice? {
        settings.terminals.first { $0.name == settings.terminal }
    }

    var editorApp: AppChoice? {
        settings.editors.first { $0.name == settings.editor }
    }

    // The sample data keeps the defaults in the settings. "newest" is the newest installed PHP
    // version.
    var siteDefaults: SiteDefaults {
        siteList?.defaults ?? SiteDefaults(
            server: WebServer(rawValue: settings.defaultServer) ?? .nginx,
            php: settings.defaultPHP == "newest" ? nil : settings.defaultPHP,
            node: settings.defaultNode,
            wordPress: settings.defaultWordPress
        )
    }

    // A change does not change the sites that exist (D59).
    func setSiteDefaults(_ defaults: SiteDefaults) {
        guard isLive else {
            settings.defaultServer = defaults.server.rawValue
            settings.defaultPHP = defaults.php ?? "newest"
            settings.defaultNode = defaults.node
            settings.defaultWordPress = defaults.forWordPress
            return
        }

        send(.setSiteDefaults(defaults), failure: "The defaults for new sites did not change", place: .window)
    }

    // One setting for the dev servers of all sites (owner, 2026-11-15). The sample data keeps it in
    // the settings.
    var devServerStop: DevServerStop {
        siteList?.devServerStop ?? settings.devServerStop
    }

    func setDevServerStop(_ stop: DevServerStop) {
        guard isLive else {
            settings.devServerStop = stop
            return
        }

        send(.setDevServerStop(stop), failure: "The setting of the dev servers did not change", place: .settings)
    }

    // A PHP version of nil in the defaults is the newest installed version. A default that is not
    // installed anymore also gives the newest version, as in nexusd.
    var defaultPHP: String {
        if let php = siteDefaults.php, installedPHPVersions.contains(php) {
            return php
        }

        return installedPHPVersions.last ?? ""
    }

    // The groups and the sites outside a group in the order of the layout, with the rules of
    // nexusd. Then the folders of projects with their sites outside a group.
    func show(_ list: SiteList, layout: [SiteLayoutEntry]? = nil) {
        let infos = Dictionary(list.sites.map { ($0.hosts.first ?? "", $0) }) { first, _ in first }
        let outside = list.sites.filter { $0.parkedFolder == nil }.compactMap(\.hosts.first)
        let layout = (layout ?? list.layout).normalized(hosts: Set(infos.keys), outside: outside)
        var grouped: Set<String> = []

        var entries: [SiteEntry] = layout.compactMap { entry in
            switch entry {
            case .site(let host):
                return infos[host].map { .site(SiteItem($0, group: nil)) }
            case .group(let name, let hosts):
                grouped.formUnion(hosts)
                return .group(SiteGroup(name: name, sites: hosts.compactMap { infos[$0].map { SiteItem($0, group: name) } }))
            }
        }

        for path in list.parkedFolders {
            let sites = list.sites.filter { $0.parkedFolder == path && !grouped.contains($0.hosts.first ?? "") }
            entries.append(.parked(ParkedFolder(path: (path as NSString).abbreviatingWithTildeInPath, sites: sites.map { SiteItem($0, group: nil) })))
        }

        siteLayout = layout
        useTLD(list.tld)
        siteEntries = entries
    }

    // A new dev TLD renames the open site too, so its screen stays open.
    func useTLD(_ tld: String) {
        if case .site(let host) = selection, tld != settings.tld {
            selection = .site(HostName.movingTLD(host, from: settings.tld, to: tld))
        }

        settings.tld = tld
    }

    // A site runs when nginx runs. A PHP site also needs its PHP version, and an Apache site also
    // needs Apache.
    func health(of site: SiteItem) -> Health {
        guard isLive else {
            return site.health
        }

        if site.problem != nil {
            return .failed
        }

        let php = site.kind == .php ? [ServiceID.php(line: site.php)] : []
        let apache = site.kind == .php && site.webServer == .apache ? [ServiceID.apache] : []
        let needed = [ServiceID.nginx] + php + apache
        let app = site.kind == .node ? [Health(app: site.app)] : []
        let healths = needed.map { service($0)?.health ?? .stopped } + app

        if healths.allSatisfy({ $0 == .running }) {
            return .running
        }

        if healths.contains(.failed) {
            return .failed
        }

        return healths.contains(.attention) ? .attention : .stopped
    }

    func openInBrowser(_ site: SiteItem) {
        openInBrowser(site.url)
    }

    func openInBrowser(_ link: String) {
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    func showInFinder(_ site: SiteItem) {
        NSWorkspace.shared.activateFileViewerSelecting([site.folderURL])
    }

    func open(_ site: SiteItem, in app: AppChoice) {
        guard let location = app.location else {
            return
        }

        Task {
            do {
                if PortalSession.isPortal(location) {
                    try await PortalSession.open(site.folderURL, in: location)
                    return
                }

                try await NSWorkspace.shared.open([site.folderURL], withApplicationAt: location, configuration: NSWorkspace.OpenConfiguration())
            } catch {
                failure = ActionFailure(title: "\(app.name) did not open \(site.host)", message: error.localizedDescription, place: .window)
            }
        }
    }

    // The sheet shows the failure itself, so the user can change the values. The answer is nil
    // when nexusd added the site or the folder. settings holds the kind, the command, the address and
    // the Node line.
    func addSite(folder: URL, host: String, aliases: [String], group: String?, server: WebServer, php: String?, settings: SiteChange) async -> String? {
        let request = NexusRequest.addSite(folder: folder.path(percentEncoded: false), host: host, aliases: aliases, php: php, server: server, group: group, runsAs: settings.runsAs, command: settings.command, address: settings.address, node: settings.node, workspaceDatabases: settings.workspaceDatabases?.kind)
        let failure = await failureMessage(of: request)

        if failure == nil {
            selection = .site(host)
        }

        return failure
    }

    func park(folder: URL, server: WebServer, php: String) async -> String? {
        await failureMessage(of: .park(folder: folder.path(percentEncoded: false), php: php, server: server))
    }

    func createWorktree(branch: String, of site: SiteItem) async {
        _ = await perform(.createWorktree(folder: site.folderURL.path(percentEncoded: false), branch: branch), failure: "Nexus did not make a workspace for \(branch)", place: .window)
    }

    func retry(_ workspace: WorkspaceInfo, of site: SiteItem) async {
        _ = await perform(.retryWorkspace(host: site.host, name: workspace.name), failure: "\(workspace.name) did not start again", place: .window)
    }

    // The alert names the days of the trash. So it opens after one read of the settings.
    func askToRemove(_ workspace: WorkspaceInfo, of site: SiteItem) {
        Task {
            removal = .workspace(workspace, of: site, dumpDays: await workspaceSettings().keptDumpDays)
        }
    }

    // The setting "Keep database dumps for".
    func dumpDays() async -> Int {
        await workspaceSettings().dumpDays
    }

    // Without an answer of nexusd the settings are the defaults.
    private func workspaceSettings() async -> WorkspaceSettings {
        guard isLive, case .answer(.workspaceSettings(let settings)) = await outcome(of: .workspaceSettings) else {
            return WorkspaceSettings()
        }

        return settings
    }

    func isRemoving(_ workspace: WorkspaceInfo) -> Bool {
        removingWorktrees.contains(workspace.worktree)
    }

    // No text after a removal that worked. The row goes (owner, 2026-11-15). A refusal of git shows
    // its reason with Show in Finder.
    func removeWorkspace(_ workspace: WorkspaceInfo, of site: SiteItem) {
        removeAndShowRefusals([workspace], of: site)
    }

    // One refusal of git gets the alert "<name> was not removed" with Show in Finder. More refusals
    // share one alert with the reason of each workspace (owner, 2026-11-15).
    func removeAndShowRefusals(_ workspaces: [WorkspaceInfo], of site: SiteItem) {
        Task {
            switch await removeWorkspaces(workspaces, of: site) {
            case .answer(.workspaceRemovals(let result)) where !result.kept.isEmpty:
                failure = removalFailure(of: result.kept.map(\.name), message: result.kept.map(\.reason).joined(separator: "\n"), in: workspaces)
            case .failure(let message):
                failure = removalFailure(of: workspaces.map(\.name), message: message, in: workspaces)
            case .answer, .portInUse, nil:
                break
            }
        }
    }

    private func removalFailure(of names: [String], message: String, in workspaces: [WorkspaceInfo]) -> ActionFailure {
        guard names.count == 1, let name = names.first else {
            return ActionFailure(title: "\(Count.text(names.count, "workspace")) were not removed", message: message, place: .window)
        }

        let folder = workspaces.first { $0.name == name }.flatMap { existingPath($0.worktree) }
        return ActionFailure(title: "\(name) was not removed", message: message, place: .window, folder: folder)
    }

    // One request for all names (3a and 3b). The rows show "Removing" until the answer. A row that
    // git removed keeps it until the next site list of nexusd. The warnings of the commands before
    // removal go to activity.log only (owner, 2026-11-15). The --sample app has no nexusd. Its rows
    // stay "Removing", so a check of the look shows that state.
    func removeWorkspaces(_ workspaces: [WorkspaceInfo], of site: SiteItem) async -> RequestOutcome? {
        let worktrees = Set(workspaces.map(\.worktree))

        removingWorktrees.formUnion(worktrees)

        let reply = await outcome(of: .removeWorkspaces(host: site.host, names: workspaces.map(\.name)))

        switch reply {
        case .answer(.workspaceRemovals(let result)):
            result.warnings.forEach { ActivityTracker.log.write("removal", $0) }

            let kept = Set(result.kept.map(\.name))
            removingWorktrees.subtract(workspaces.filter { kept.contains($0.name) }.map(\.worktree))
        case nil where !isLive:
            break
        default:
            removingWorktrees.subtract(worktrees)
        }

        return reply
    }

    func restartApp(of site: SiteItem, workspace: String? = nil) async {
        _ = await perform(.restartApp(host: site.host, workspace: workspace), failure: "The app of \(workspace ?? site.host) did not start again", place: .window)
    }

    // "Stop Now" and "Start" of the menu of a workspace row keep "Stop when idle" (owner,
    // 2026-11-15). The next site list of nexusd shows the new state.
    func stopWorkspace(_ workspace: WorkspaceInfo, of site: SiteItem) async {
        _ = await perform(.stopWorkspace(host: site.host, name: workspace.name), failure: "\(workspace.name) did not stop", place: .window)
    }

    func startWorkspace(_ workspace: WorkspaceInfo, of site: SiteItem) async {
        _ = await perform(.startWorkspace(host: site.host, name: workspace.name), failure: "\(workspace.name) did not start", place: .window)
    }

    func setKeepAwake(_ keepAwake: Bool, _ workspace: WorkspaceInfo, of site: SiteItem) async {
        _ = await perform(.setKeepAwake(host: site.host, name: workspace.name, keepAwake: keepAwake), failure: "\"Stop when idle\" of \(workspace.name) did not change", place: .window)
    }

    // The keys that Nexus sets in the .env of each workspace. A site that is no Laravel application,
    // or an application that the probe cannot read, gives no list.
    func workspaceEnv(of site: SiteItem) async -> [WorkspaceEnvKey] {
        guard case .answer(.workspaceEnv(let keys)) = await outcome(of: .workspaceEnv(host: site.host)) else {
            return []
        }

        return keys
    }

    // A site that is no Laravel application, or an application that the probe cannot read, gives no
    // list.
    func backgroundPreset(of site: SiteItem) async -> [String] {
        guard case .answer(.backgroundPreset(let commands)) = await outcome(of: .backgroundPreset(host: site.host)) else {
            return []
        }

        return commands
    }

    func failureOfEdit(_ site: SiteItem, _ change: SiteChange) async -> String? {
        await failureMessage(of: .editSite(host: site.host, change: change))
    }

    private func failureMessage(of request: NexusRequest) async -> String? {
        switch await outcome(of: request) {
        case .failure(let message):
            message
        case .portInUse(let conflict):
            conflict.description
        case .answer, nil:
            nil
        }
    }

    // The screen keeps the new value while nexusd works. The answer is false when nexusd
    // refused the change, so the screen can show the old value again.
    func editSite(_ site: SiteItem, _ change: SiteChange) async -> Bool {
        guard isLive else {
            return true
        }

        return await perform(.editSite(host: site.host, change: change), failure: "\(site.host) did not change", place: .window) != nil
    }

    // nginx -t or httpd -t checks the lines first. A refused line keeps the draft and shows the
    // error, so the user can correct the line.
    func saveSiteLines(of site: SiteItem) {
        let host = site.host
        let key = site.linesKey
        let lines = siteLinesDrafts.lines(of: key, saved: site.serverLines)

        guard client != nil else {
            showSavedSiteLines(lines, of: site)
            return
        }

        siteLinesDrafts.saving.insert(key)

        Task {
            let response = await perform(.setSiteLines(host: host, lines: lines), failure: "\(host) did not get the new lines", place: .window)
            siteLinesDrafts.saving.remove(key)

            switch response {
            case .invalidSiteLines(let error):
                siteLinesDrafts.errors[key] = SettingsError(line: error.line, message: error.message)
            case .done:
                showSavedSiteLines(lines, of: site)
            default:
                break
            }
        }
    }

    // The next event of nexusd has the same lines. Until then the editor shows the saved lines.
    private func showSavedSiteLines(_ lines: [String], of site: SiteItem) {
        siteLinesDrafts.finishSave(of: site.linesKey, lines: lines)
        siteEntries = siteEntries.map { entry in entry.changingSite(site.host) { site in site.serverLines = lines } }
    }

    func confirm(_ removal: Removal) {
        switch removal {
        case .site(let site):
            send(.removeSite(host: site.host), failure: "\(site.host) was not removed", place: .window) { [weak self] removed in
                if removed, site.parkedFolder == nil, self?.selection == .site(site.host) {
                    self?.selection = .overview
                }
            }
        case .parkedFolder(let folder):
            let path = (folder.path as NSString).expandingTildeInPath
            send(.unpark(folder: path), failure: "Nexus still uses \(folder.name)", place: .window)
        case .package(let package):
            remove(package)
        case .workspace(let workspace, let site, _):
            removeWorkspace(workspace, of: site)
        }
    }

    // A site out of a group goes to the end of the sites outside a group, because the layout
    // does not name it. A site of a parked folder goes back into that folder.
    func move(_ site: SiteItem, toGroup group: String?) {
        changeLayout(siteLayout.moving(site.host, toGroup: group), failure: "\(site.host) did not move")
    }

    func hasGroup(named name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return siteLayout.contains { $0.groupName?.lowercased() == name }
    }

    func createGroup(_ name: String, moving host: String?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        if let host, let site = site(host) {
            changeLayout(siteLayout.moving(site.host, toGroup: name), failure: "Nexus did not make the group \(name)")
            return
        }

        changeLayout(siteLayout + [.group(name: name, hosts: [])], failure: "Nexus did not make the group \(name)")
    }

    func renameGroup(_ name: String, to newName: String) {
        let newName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let layout = siteLayout.map { entry in
            entry.groupName == name ? entry.renamed(to: newName) : entry
        }

        CollapsedEntries.rename(SiteGroup.id(named: name), to: SiteGroup.id(named: newName))
        changeLayout(layout, failure: "\(name) did not get the name \(newName)")
    }

    // The sites of the group stay where the group was. A site of a parked folder goes back into
    // that folder, because the layout keeps it only in a group.
    func removeGroup(_ name: String) {
        let layout = siteLayout.flatMap { entry -> [SiteLayoutEntry] in
            guard entry.groupName == name, case .group(_, let hosts) = entry else {
                return [entry]
            }

            return hosts.map(SiteLayoutEntry.site)
        }

        changeLayout(layout, failure: "Nexus did not remove the group \(name)")
    }

    func changeLayout(_ layout: [SiteLayoutEntry], failure title: String) {
        guard let siteList else {
            return
        }

        show(siteList, layout: layout)

        send(.setSiteLayout(layout), failure: title, place: .window) { [weak self] changed in
            if !changed, let list = self?.siteList {
                self?.show(list)
            }
        }
    }
}

private extension SiteLayoutEntry {
    func renamed(to name: String) -> SiteLayoutEntry {
        guard case .group(_, let hosts) = self else {
            return self
        }

        return .group(name: name, hosts: hosts)
    }
}
