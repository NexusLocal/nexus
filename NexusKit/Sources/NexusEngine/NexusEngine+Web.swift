import Darwin
import Foundation
import NexusConfig
import NexusCore
import NexusDNS
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSupervisor
import NexusTLS
import NexusWorkspaces

struct WebPlan {
    var sites: [WebSite] = []
    var phpLines: Set<String> = []
    var changedPHPLines: Set<String> = []
    var needsApache = false
    var apacheChanged = false
    var warnings: [String] = []
    var siteSignature: [String] = []
    var lineFiles: [WebServer: [URL: String]] = [:]
}

// What a change of the web configuration starts and stops.
enum WebChange {
    // The user changed the sites. nexusd starts what the sites need and stops what no site needs.
    case sites
    // nexusd changed the sites itself, for a new project in a parked folder, a new workspace or at
    // its own start. While "Stop all services" is in effect, a web service that does not run waits
    // for "Start stopped services" (D63). A service that the user started after "Stop all
    // services" does not wait. A web service that the user stopped with nexus stop also stays
    // stopped, until the user starts it or changes a site.
    case automatic
    // A port, a module or the LAN switch changed. nexusd only reloads the running servers. So
    // the services that "Stop all services" stopped stay stopped.
    case setting
    // A link opened or ended. nexusd reloads only nginx (group 4, 4b).
    case shares

    var reloadCause: String {
        switch self {
        case .sites: "a change of the sites"
        case .automatic: "a change of the parked folders or the workspaces"
        case .setting: "a change of the web settings"
        case .shares: "a change of the public links"
        }
    }
}

// Sites, PHP, nginx and Apache (step 4).
extension NexusEngine {
    static let webPortKeys: Set<String> = [ServiceCatalog.httpPortKey, ServiceCatalog.httpsPortKey, ServiceCatalog.apacheID]

    func isWebService(_ id: String) -> Bool {
        id == ServiceCatalog.nginxID || id == ServiceCatalog.apacheID || ServiceID.phpLine(of: id) != nil
    }

    func resolvedSites(_ state: EngineState) -> [(site: Site, parked: Bool)] {
        resolveSites(state).sites
    }

    func resolvedSite(_ host: String, in state: EngineState) throws -> Site {
        guard let site = resolvedSites(state).first(where: { $0.site.host == host })?.site else {
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        return site
    }

    // An added site gets the change. A site of a parked folder becomes an added site, so it keeps
    // its new settings.
    static func changeOrAdd(_ site: Site, in state: inout EngineState, change: (inout Site) -> Void) {
        guard let index = state.sites.firstIndex(where: { $0.host == site.host }) else {
            state.sites.append(site)
            return
        }

        change(&state.sites[index])
    }

    // The added sites and the sites of the parked folders. The added sites claim their hosts
    // first, so a parked site can get its own settings as an added site. A parked site whose host
    // another site has already is left out with a warning, because two server blocks with one
    // name make nginx use only one of them.
    func resolveSites(_ state: EngineState) -> (sites: [(site: Site, parked: Bool)], conflicts: [String]) {
        var claimed = Set(state.sites.flatMap(\.hosts))
        var sites = state.sites.map { (site: $0, parked: false) }
        var conflicts: [String] = []

        for folder in state.parked {
            for site in folder.sites(tld: state.tld) {
                if state.sites.contains(where: { $0.host == site.host }) {
                    continue
                }

                guard !claimed.contains(site.host) else {
                    conflicts.append("\(site.folder.path(percentEncoded: false)) does not run, because another site has the host \(site.host) already.")
                    continue
                }

                claimed.insert(site.host)
                sites.append((site, true))
            }
        }

        return (sites.sorted { $0.site.host < $1.site.host }, conflicts)
    }

    // Why a site does not run, or nil when it can run. Only a PHP site needs PHP (D67).
    static func problem(of site: Site, installed: [InstalledRuntime], checksNginx: Bool = true, layout: SiteLayout? = nil) -> String? {
        if checksNginx, !installed.contains(where: { $0.name == "nginx" }) {
            return "Every site needs nginx, and nginx is not installed. Run: nexus install nginx 1.30"
        }

        switch site.kind {
        case .php:
            return phpProblem(of: site, installed: installed, documentRoot: layout?.documentRoot ?? site.documentRoot)
        case .node:
            return nodeProblem(of: site, installed: installed)
        case .proxy:
            guard site.address != nil else {
                return "It runs as a proxy, and it has no address. Run: nexus site edit \(site.host) --address 3000"
            }

            return hostProblem(of: site)
        }
    }

    private static func phpProblem(of site: Site, installed: [InstalledRuntime], documentRoot: URL) -> String? {
        guard installed.contains(where: { $0.name == "php" && $0.line == site.php }) else {
            return "PHP \(site.php) is not installed. Run: nexus install php \(site.php)"
        }

        guard site.server == .nginx || installed.contains(where: { $0.name == "httpd" }) else {
            return "It uses Apache, and Apache is not installed. Run: nexus install httpd 2.4"
        }

        if let problem = hostProblem(of: site) {
            return problem
        }

        do {
            try WebConfigPath.validate(documentRoot)
        } catch {
            return ErrorText.plain(error)
        }

        return nil
    }

    // A Node line from the files of the project prefers an installed line. So only a chosen line can
    // be missing when another line is installed.
    private static func nodeProblem(of site: Site, installed: [InstalledRuntime]) -> String? {
        guard installed.contains(where: { $0.name == "node" }) else {
            return "A Node.js app needs Node, and Node is not installed. Run: nexus install node 24"
        }

        if let line = site.node, !installed.contains(where: { $0.name == "node" && $0.line == line }) {
            return "Node \(line) is not installed. Run: nexus install node \(line)"
        }

        guard site.command != nil || site.nodeProject?.command != nil else {
            return "package.json has no dev or start script. Set a command, for example: nexus site edit \(site.host) --command \"npm run dev\""
        }

        return hostProblem(of: site)
    }

    private static func hostProblem(of site: Site) -> String? {
        do {
            _ = try site.hosts.map(HostName.validatedAllowingWildcard)
        } catch {
            return ErrorText.plain(error)
        }

        return nil
    }

    // What the configuration of nginx and Apache takes from the sites. A new public folder in a
    // project changes its document root. appPorts holds the port of each Node.js app by its host.
    // The type of a PHP project gives the rules of WordPress in nginx.
    static func signature(of sites: [Site], appPorts: [String: Int], noticeHosts: Set<String>, layouts: [String: SiteLayout]) -> [String] {
        sites.map { site in
            let layout = layouts[site.host] ?? SiteLayout(of: site)
            let backend = switch site.kind {
            case .php where noticeHosts.contains(site.host): "notice"
            case .php: "\(layout.documentRoot.path(percentEncoded: false)) \(site.php) \(site.server.rawValue) \(layout.projectType.rawValue)"
            case .node: "node \(appPorts[site.host].map(String.init) ?? "")"
            case .proxy: "proxy \(site.address ?? "")"
            }

            return "\(site.hosts.joined(separator: " ")) \(backend)\(layout.network.map { " \($0.rawValue)" } ?? "")"
        }
    }

    // The port of each Node.js app by its host. The main checkout has its port in appPorts, and a
    // workspace has its port in its record. sites holds the sites without their workspaces.
    func appPortsByHost(_ state: EngineState, sites: [Site]) -> [String: Int] {
        var ports: [String: Int] = [:]

        for (key, group) in Dictionary(grouping: sites, by: ProjectFolder.workspaceKey(of:)) where group.contains(where: { $0.kind == .node }) {
            for site in group where site.kind == .node {
                ports[site.host] = state.appPorts[key]
            }

            for workspace in state.worktrees[key]?.workspaces ?? [] {
                if let host = workspace.site(of: group, tld: state.tld)?.host {
                    ports[host] = workspace.ports[NodeAppLaunch.portName]
                }
            }
        }

        return ports
    }

    // Each Node.js app in a main checkout keeps its port. A site that went away gives its port back.
    // A setup chooses the ports of a workspace at the same time and outside this queue. So these
    // ports come from their own range, below the ports of the workspaces.
    private func assignAppPorts(_ state: EngineState, sites: [Site]) async throws -> EngineState {
        let keys = Set(sites.filter { $0.kind == .node }.map(ProjectFolder.workspaceKey(of:)))
        let assigned = freePorts(for: keys.sorted(), keeping: state.appPorts, from: Self.firstAppPort, in: state)

        guard assigned != state.appPorts else {
            return state
        }

        try await stateStore.update { $0.appPorts = assigned }
        return await stateStore.current()
    }

    // Each name that the DNS server does not answer needs a line in /etc/hosts. A name with *.
    // cannot have one.
    func etcHosts(_ state: EngineState) -> [String] {
        let sites = resolvedSites(state).map(\.site)
        let names = (sites + workspaceSites(state, resolved: sites).sites).flatMap(\.hosts)
            .filter { !HostName.dnsAnswers($0, tld: state.tld) && !$0.hasPrefix("*.") }

        return Set(state.hosts).union(names).sorted()
    }

    func runtime(named name: String, line: String) async -> InstalledRuntime? {
        await installer.installedRuntimes().first { $0.name == name && $0.line == line }
    }

    func newestRuntime(named name: String) async -> InstalledRuntime? {
        Self.newest(name, in: await installer.installedRuntimes())
    }

    static func newest(_ name: String, in installed: [InstalledRuntime]) -> InstalledRuntime? {
        installed.filter { $0.name == name }.max { VersionLine.isOlder($0.line, than: $1.line) }
    }

    func url(for host: String) async -> String {
        Self.url(for: host, in: await stateStore.current())
    }

    static func url(for host: String, in state: EngineState) -> String {
        "https://\(host)\(NginxSettings.portSuffix(state.ports[ServiceCatalog.httpsPortKey] ?? 443, standard: 443))"
    }

    private func webBackend(of site: Site, appPort: Int?, documentRoot: URL, xdebugLines: Set<String>) -> WebBackend? {
        switch site.kind {
        case .php:
            .php(server: site.server, documentRoot: documentRoot, socket: paths.phpSocket(line: site.php), xdebugSocket: xdebugLines.contains(site.php) ? paths.xdebugSocket(line: site.php) : nil)
        case .node:
            appPort.map { .app(port: $0, framework: site.nodeProject?.framework) }
        case .proxy:
            site.address.map { .proxy(address: $0) }
        }
    }

    // Writes every configuration file and checks it with the program that reads it. A file
    // that the check refuses goes back to its old content, so a running server keeps working.
    func writeWebConfig() async throws -> WebPlan {
        let current = await stateStore.current()
        let resolved = resolveSites(current)
        let ownSites = resolved.sites.map(\.site)
        let state = try await assignAppPorts(current, sites: ownSites)
        let workspaces = workspaceSites(state, resolved: ownSites)
        let sites = ownSites + workspaces.sites
        let appPorts = appPortsByHost(state, sites: ownSites)
        let installed = await installer.installedRuntimes()
        let debugLines = xdebugLines(state, installed: installed)
        let apache = await newestRuntime(named: "httpd")
        let layouts = SiteLayout.of(sites)
        var plan = WebPlan(warnings: resolved.conflicts + workspaces.conflicts.values.sorted(), siteSignature: Self.signature(of: sites, appPorts: appPorts, noticeHosts: workspaces.noticeHosts, layouts: layouts))
        let root = sites.isEmpty ? nil : try certificateAuthority.root()
        let linkTargets = shareTargets(state, sites: ownSites, sitesOfRecord: workspaces.sitesOfRecord, conflicts: workspaces.conflicts)
        let linked = linkedShares(state, targets: linkTargets)

        endSharesOfGoneHosts(state, targets: linkTargets)

        // A site that cannot run is left out with a warning, so it does not stop the others.
        // Without nginx no site runs. The check below the loop says that. A workspace of a Node.js
        // app gets its port in its setup, and it waits for that port.
        for site in sites {
            let layout = layouts[site.host] ?? SiteLayout(of: site)

            if let problem = Self.problem(of: site, installed: installed, checksNginx: false, layout: layout) {
                plan.warnings.append("\(site.host) does not run. \(problem)")
                continue
            }

            let runsNoPHP = workspaces.noticeHosts.contains(site.host)
            let notice = WebBackend.notice(title: Self.wordPressWorkspaceTitle, text: Self.wordPressWorkspaceReason)

            guard let root, let backend = runsNoPHP ? notice : webBackend(of: site, appPort: appPorts[site.host], documentRoot: layout.documentRoot, xdebugLines: debugLines) else {
                continue
            }

            let hosts = layout.hosts(of: site, tld: state.tld)
            let certificate = try certificateAuthority.hostCertificate(for: hosts, root: root, allowingWildcards: true)
            var linesFile: URL?

            // The custom lines that the webserver of a PHP site includes (owner, 2026-11-14). A
            // notice page of a workspace runs no PHP, so it gets none.
            if case .php = backend, let customLines = site.serverLines {
                let file = paths.siteLinesFile(site.host, server: site.server)
                plan.lineFiles[site.server, default: [:]][file] = SiteLinesFile.contents(customLines, server: site.server)
                linesFile = file
            }

            plan.sites.append(WebSite(
                hosts: hosts,
                backend: backend,
                certificate: certificate.certificateFile,
                key: certificate.keyFile,
                accessLog: paths.siteLog(site.host),
                project: layout.projectType,
                network: layout.network,
                customLines: linesFile,
                devServer: runsNoPHP ? nil : devServerFiles(of: site, layout: layout),
                share: siteShare(for: site.host, in: linked, phpLine: Self.sharePHPLine(of: backend, php: site.php))
            ))

            if site.kind == .php, !runsNoPHP {
                plan.phpLines.insert(site.php)
            }
        }

        plan.needsApache = plan.sites.contains(where: \.usesApache)
        try FileManager.default.createDirectory(at: paths.siteLogs, withIntermediateDirectories: true)

        for line in plan.phpLines.sorted() where try await writePHPConfig(line: line, state: state) {
            plan.changedPHPLines.insert(line)
        }

        guard let nginx = await newestRuntime(named: "nginx") else {
            if plan.sites.isEmpty {
                return plan
            }
            throw RuntimeError.unsupported("The sites need nginx. Run: nexus install nginx 1.30")
        }

        let nginxPorts = try await ports(for: nginx)
        let nginxModules = Self.nginxModules(of: nginx)
        var apachePort = 0

        // Apache gets its file also without Apache sites, so nexus start apache always works.
        if let apache {
            apachePort = try await ports(for: apache)[ServiceCatalog.apacheID] ?? 0
            let modules = ApacheConfig.dependencies.loadOrder(state.apacheModules ?? ApacheConfig.defaultModules, available: Self.apacheModules(of: apache))
            let settings = ApacheSettings(port: apachePort, runtime: apache.folder, runFolder: paths.run, modules: modules)
            try FileManager.default.createDirectory(at: paths.run.appending(path: "apache"), withIntermediateDirectories: true)
            let previous = try? Data(contentsOf: paths.apacheConfig)
            try writeChecked(try ApacheConfig.render(sites: plan.sites, settings: settings), to: paths.apacheConfig, lines: plan.lineFiles[.apache] ?? [:], in: paths.siteLinesFolder(.apache)) {
                try checkApache(apache)
            }
            plan.apacheChanged = previous != (try? Data(contentsOf: paths.apacheConfig))
        }

        let settings = NginxSettings(
            httpPort: nginxPorts[ServiceCatalog.httpPortKey] ?? 80,
            httpsPort: nginxPorts[ServiceCatalog.httpsPortKey] ?? 443,
            apachePort: apachePort,
            lanAccess: state.lanAccess,
            runtime: nginx.folder,
            runFolder: paths.run,
            modules: Self.modules(NginxConfig.dependencies.loadOrder(state.nginxModules, available: nginxModules), available: nginxModules, withShares: !linked.isEmpty)
        )

        let temporaryFolders = ["client_body", "proxy", "fastcgi", "uwsgi", "scgi"].map { paths.run.appending(path: "nginx/\($0)") }

        for folder in temporaryFolders + [settings.pages] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let unknownSitePage = ErrorPages.unknownSite(hosts: plan.sites.compactMap(\.hosts.first), httpsPort: settings.httpsPort)
        _ = try Self.writeIfChanged(unknownSitePage, to: settings.pages.appending(path: ErrorPages.unknownSiteFile))

        viteAppFolders = Self.viteAppFolders(of: sites)

        let shareBlocks = linked.map { record in
            shareBlock(for: record, site: plan.sites.first { $0.hosts.first == record.host })
        }

        watchShareHotFiles(linked, sites: plan.sites)

        try writeShareScripts(shareBlocks, settings: settings)
        try writeChecked(try NginxConfig.render(sites: plan.sites, shares: shareBlocks, requestScript: paths.shareRequestScript, settings: settings), to: paths.nginxConfig, lines: plan.lineFiles[.nginx] ?? [:], in: paths.siteLinesFolder(.nginx)) {
            try checkNginx(nginx)
        }

        watchAccessLogs(state, sitesOfRecord: workspaces.sitesOfRecord, conflicts: workspaces.conflicts)
        return plan
    }

    private func checkApache(_ apache: InstalledRuntime) throws {
        try Self.check(apache.folder.appending(path: "bin/httpd"), ["-t", "-f", paths.apacheConfig.path(percentEncoded: false)], server: .apache)
    }

    private func checkNginx(_ nginx: InstalledRuntime) throws {
        let nginxFolder = paths.nginxConfig.deletingLastPathComponent()
        try Self.check(nginx.folder.appending(path: "sbin/nginx"), ["-t", "-p", nginxFolder.path(percentEncoded: false), "-c", paths.nginxConfig.path(percentEncoded: false), "-e", "stderr"], server: .nginx)
    }

    // Checks the files of a webserver as they are on disk now.
    func writtenConfigPasses(_ server: WebServer) async -> Bool {
        guard let runtime = await newestRuntime(named: server == .apache ? "httpd" : "nginx") else {
            return true
        }

        return (try? server == .apache ? checkApache(runtime) : checkNginx(runtime)) != nil
    }

    // Returns true when the configuration of this PHP version changed.
    func writePHPConfig(line: String, state: EngineState) async throws -> Bool {
        guard let runtime = await runtime(named: "php", line: line) else {
            throw RuntimeError.unsupported("PHP \(line) is not installed. Run: nexus install php \(line)")
        }

        let folder = paths.phpConfigFolder(line: line)
        let confD = folder.appending(path: "conf.d", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)

        let ini = folder.appending(path: "php.ini")
        if !FileManager.default.fileExists(atPath: ini.path(percentEncoded: false)) {
            let template = (try? String(contentsOf: runtime.folder.appending(path: "share/php.ini-development"), encoding: .utf8)) ?? ""
            try Data(PHPConfig.initialIni(template: template, timezone: TimeZone.current.identifier).utf8).write(to: ini)
        }

        let enabled = state.phpExtensions[line] ?? PHPConfig.defaultExtensions
        let (directory, available) = Self.phpExtensions(of: runtime)
        let hasXdebug = available.contains("xdebug")
        let smtpPort = try await smtpPort(in: state)
        let mailLines = try PHPConfig.mailLines(command: paths.bin.appending(path: "nexus"), smtpPort: smtpPort)
        let customLines = state.phpCustomSettings[line] ?? []
        let customIni = PHPConfig.customIni(lines: customLines)
        let phpIni = hasXdebug ? (try? String(contentsOf: ini, encoding: .utf8)) ?? "" : ""
        let userLoadsXdebug = hasXdebug && PHPConfig.userLoadsXdebug(phpIni: phpIni, customLines: customLines)

        // A php.ini that loads Xdebug itself keeps its own Xdebug settings. conf.d comes after
        // php.ini, so the lines of Nexus would replace them.
        let phpIniLoadsXdebug = hasXdebug && PHPConfig.userLoadsXdebug(phpIni: phpIni, customLines: [])
        let nexusIni = try PHPConfig.nexusIni(extensionDirectory: directory, extensions: PHPConfig.confDExtensions(enabled: enabled, available: available), mailLines: mailLines, xdebugSettings: hasXdebug && !phpIniLoadsXdebug)
        let poolUsesStub = await poolUsesDumpStub(line: line)

        // No await from here on. So no other write of this PHP version comes between the stub and
        // the pool that names it.
        let dumps = writeDumpFiles(line: line, state: state, keepingStub: poolUsesStub)
        let errorLog = paths.phpErrorLog(line: line)
        let fpm = try PHPConfig.fpmConfig(socket: paths.phpSocket(line: line), pidFile: paths.run.appending(path: "php-\(line).pid"), prepend: dumps.stub, shareSocket: paths.phpShareSocket(line: line), phpIniLoadsXdebug: userLoadsXdebug, errorLog: errorLog)
        let xdebugFPM = hasXdebug ? try PHPConfig.fpmConfig(socket: paths.xdebugSocket(line: line), pidFile: paths.run.appending(path: "xdebug-\(line).pid"), prepend: dumps.stub, xdebug: true, errorLog: errorLog) : nil

        try Self.writeScanFolder(named: PHPConfig.coverageFolderName, iniName: PHPConfig.coverageIniName, ini: PHPConfig.coverageIni, in: folder)
        let xdebugIniChanged = try Self.writeScanFolder(named: PHPConfig.xdebugFolderName, iniName: PHPConfig.xdebugIniName, ini: hasXdebug ? PHPConfig.xdebugIni(loadsExtension: !userLoadsXdebug) : nil, in: folder)
        let xdebugFPMChanged = try Self.writeOrRemove(xdebugFPM, to: folder.appending(path: PHPConfig.xdebugFPMConfigName))

        let fpmChanged = try Self.writeIfChanged(fpm, to: folder.appending(path: "php-fpm.conf"))
        let iniChanged = try Self.writeIfChanged(nexusIni, to: confD.appending(path: PHPConfig.nexusIniName))
        let customChanged = try Self.writeIfChanged(customIni, to: confD.appending(path: PHPConfig.customIniName))
        phpLinesWrittenAtStart?.insert(line)
        return fpmChanged || iniChanged || customChanged || dumps.stubChanged || xdebugFPMChanged || xdebugIniChanged
    }

    // Each PHP version writes its configuration again. A running PHP-FPM reads it at once. The
    // result holds the error of each version that failed. The caller runs it inside serialWeb, as
    // each other change of the PHP configuration.
    func rewritePHPConfigs() async -> [(line: String, error: any Error)] {
        var failures: [(line: String, error: any Error)] = []

        for runtime in await installer.installedRuntimes() where runtime.name == "php" {
            let id = ServiceCatalog.phpID(line: runtime.line)

            do {
                if try await writePHPConfig(line: runtime.line, state: await stateStore.current()), await supervisor.state(of: id)?.isActive == true {
                    await signalPHP(line: runtime.line, SIGUSR2)
                }
            } catch {
                failures.append((runtime.line, error))
            }
        }

        return failures
    }

    // The extension folder has a name with the API version, for example
    // no-debug-non-zts-20250925. It is the folder that holds .so files.
    static func phpExtensions(of runtime: InstalledRuntime) -> (directory: URL, available: Set<String>) {
        let root = runtime.folder.appending(path: "lib/php/extensions", directoryHint: .isDirectory)
        let folders = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for folder in folders {
            let available = Set(files(in: folder, suffix: ".so").map { String($0.dropLast(3)) })
            if !available.isEmpty {
                return (folder, available)
            }
        }

        return (root, [])
    }

    // The folders that hold the .so files of a runtime. PHP has a folder with the API version in
    // its name.
    static func toggleFolders(of runtime: InstalledRuntime) -> [URL] {
        switch runtime.name {
        case "php":
            let root = runtime.folder.appending(path: "lib/php/extensions", directoryHint: .isDirectory)
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            return [root] + folders.sorted { $0.lastPathComponent < $1.lastPathComponent }
        case "httpd", "nginx":
            return [runtime.folder.appending(path: "modules", directoryHint: .isDirectory)]
        default:
            return []
        }
    }

    static func apacheModules(of runtime: InstalledRuntime) -> Set<String> {
        Set(files(in: runtime.folder.appending(path: "modules"), suffix: ".so").filter { $0.hasPrefix("mod_") }.map { String($0.dropFirst(4).dropLast(3)) })
            .subtracting(ApacheConfig.otherMPMs)
    }

    static func nginxModules(of runtime: InstalledRuntime) -> Set<String> {
        Set(files(in: runtime.folder.appending(path: "modules"), suffix: ".so").map { String($0.dropLast(3)) })
    }

    private static func files(in folder: URL, suffix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).filter { $0.hasSuffix(suffix) }
    }

    // Starts what the sites need and makes the running servers read their new configuration. A
    // web service that no site needs stops, unless the user started it with nexus start. See
    // WebChange for what each kind of change starts and stops.
    @discardableResult
    func applyWeb(_ change: WebChange = .sites) async throws -> [String] {
        let plan = try await writeWebConfig()
        let state = await stateStore.current()
        let enabled = state.enabledServices

        switch change {
        case .sites, .automatic:
            var needed: Set<String> = []
            var waiting: Set<String> = []
            let stopAllInEffect = change == .automatic && !state.stoppedByStopAll.isEmpty
            let stoppedByHand = change == .automatic ? servicesStoppedByHand : []
            let waits = { (id: String) in
                stoppedByHand.contains(id) || stopAllInEffect && (state.stoppedByStopAll.contains(id) || !enabled.contains(id))
            }

            for line in plan.phpLines.sorted() {
                let id = ServiceCatalog.phpID(line: line)
                needed.insert(id)

                if try await !ensureRunning(id, reload: plan.changedPHPLines.contains(line) ? SIGUSR2 : nil, waits: waits(id), cause: nil) {
                    waiting.insert(id)
                }
            }

            for status in await supervisor.status() where status.state.isActive {
                if let line = ServiceID.phpLine(of: status.id), !plan.phpLines.contains(line), !enabled.contains(status.id) {
                    try await supervisor.stop(status.id, cause: "no site uses PHP \(line)")
                }
            }

            await syncXdebugServices()

            for (id, isNeeded, signal) in [(ServiceCatalog.apacheID, plan.needsApache, SIGUSR1), (ServiceCatalog.nginxID, !plan.sites.isEmpty, SIGHUP)] {
                if isNeeded {
                    needed.insert(id)
                }

                if try await !apply(id, needed: isNeeded, enabled: enabled, reload: signal, waits: waits(id), cause: change.reloadCause) {
                    waiting.insert(id)
                }
            }

            // A needed service that runs leaves the list of "Stop all services", as after nexus
            // start. Otherwise it waits again at the next start of nexusd, although it ran.
            let running = needed.subtracting(waiting)
            let waitingForStopAll = waiting.subtracting(stoppedByHand)
            servicesStoppedByHand.subtract(running)

            if !waitingForStopAll.isEmpty || !running.isDisjoint(with: state.stoppedByStopAll) {
                try await stateStore.update {
                    $0.stoppedByStopAll.formUnion(waitingForStopAll)
                    $0.stoppedByStopAll.subtract(running)
                }
            }
        case .setting:
            for line in plan.changedPHPLines.sorted() where await supervisor.state(of: ServiceCatalog.phpID(line: line))?.isActive == true {
                try await reload(ServiceCatalog.phpID(line: line), SIGUSR2, cause: nil)
            }

            await syncXdebugServices()

            for (id, signal) in [(ServiceCatalog.apacheID, SIGUSR1), (ServiceCatalog.nginxID, SIGHUP)] where await supervisor.state(of: id)?.isActive == true {
                try await reload(id, signal, cause: change.reloadCause)
            }
        case .shares:
            // A link of a WordPress site writes or removes the stub of its PHP version (group 4, 4c).
            for line in plan.changedPHPLines.sorted() where await supervisor.state(of: ServiceCatalog.phpID(line: line))?.isActive == true {
                try await reload(ServiceCatalog.phpID(line: line), SIGUSR2, cause: nil)
            }

            // A link of an Apache site with hidden error details sends PHP to the pool nexus-share
            // (group 4, 4d).
            if plan.apacheChanged, await supervisor.state(of: ServiceCatalog.apacheID)?.isActive == true {
                try await reload(ServiceCatalog.apacheID, SIGUSR1, cause: change.reloadCause)
            }

            if await supervisor.state(of: ServiceCatalog.nginxID)?.isActive == true {
                try await reload(ServiceCatalog.nginxID, SIGHUP, cause: change.reloadCause)
            }
        }

        // Only a change that the servers took counts. After a failure, the next change in a
        // parked folder tries again.
        appliedSites = plan.siteSignature
        automaticWebFailure = nil

        if etcHosts(await stateStore.current()) != writtenHosts ?? [] {
            await applySystemFiles()
        }

        return plan.warnings
    }

    // Returns false when a needed service waits for "Start stopped services".
    private func apply(_ id: String, needed: Bool, enabled: Set<String>, reload: Int32, waits: Bool, cause: String) async throws -> Bool {
        let running = await supervisor.state(of: id)?.isActive == true

        if needed {
            return try await ensureRunning(id, reload: reload, waits: waits, cause: cause)
        }

        if running, enabled.contains(id) {
            try await self.reload(id, reload, cause: cause)
        } else if running {
            try await supervisor.stop(id, cause: "no site needs it")
        }

        return true
    }

    // A service that does not run stays stopped when it waits for "Start stopped services". The
    // answer is false then.
    private func ensureRunning(_ id: String, reload: Int32?, waits: Bool, cause: String?) async throws -> Bool {
        if await supervisor.state(of: id)?.isActive == true {
            if let reload {
                try await self.reload(id, reload, cause: cause)
            }
            return true
        }

        if waits {
            return false
        }

        _ = try await startService(id)
        return true
    }

    // The process stays. The supervisor gets the definition of the new configuration. So a new
    // port of Apache shows at once, without a stop of Apache. A reload that moves a service to
    // a new port waits until that port accepts connections. When it does not, the change fails.
    // PHP has no port, and only an update changes its definition. An update starts PHP again.
    // A reload with a cause gets a line in the activity log. PHP has none.
    private func reload(_ id: String, _ signal: Int32, cause: String?) async throws {
        let definition = try? await serviceDefinition(id)
        let previousPorts = await supervisor.status().first { $0.id == id }?.ports
        let nginx = id == ServiceCatalog.nginxID ? await nginxWorkers() : nil
        let reloaded = if let definition {
            await supervisor.reload(definition, signal: signal)
        } else {
            await supervisor.signal(id, signal)
        }

        if reloaded, let cause {
            activity?.write("service", "\(id) reloaded: \(cause)")
        }

        await signalXdebug(of: id, signal)

        if let definition, previousPorts != definition.ports {
            try await waitForConnections(definition)
        }

        if reloaded, let nginx {
            await waitUntilOnlyNewWorkersAccept(master: nginx.master, before: nginx.workers)
        }
    }

    private static let nginxReloadLimit: Duration = .seconds(3)

    // The master process of nginx and its workers that accept connections. Nil when the process
    // has no such worker.
    private func nginxWorkers() async -> (master: pid_t, workers: Set<pid_t>)? {
        guard let master = await supervisor.processIdentifier(of: ServiceCatalog.nginxID) else {
            return nil
        }

        let workers = NginxWorkers.accepting(of: master)

        return workers.isEmpty ? nil : (master, workers)
    }

    // After a reload the old workers of nginx accept connections for 100 ms or more (see
    // NginxWorkers). A request to a new site in that time can get no answer. So a change is
    // complete only when the old workers accept nothing. Then the first request after the answer
    // of nexusd reaches the new configuration. A reload that starts no new worker ends the wait
    // at its limit.
    private func waitUntilOnlyNewWorkersAccept(master: pid_t, before: Set<pid_t>) async {
        let deadline = ContinuousClock.now + Self.nginxReloadLimit

        while ContinuousClock.now < deadline, !NginxWorkers.servesOnlyNewConfiguration(master: master, before: before) {
            guard (try? await Task.sleep(for: .milliseconds(10))) != nil else {
                return
            }
        }
    }

    // The PHP-FPM with Xdebug of a version reads the same files as the PHP-FPM of that version. A
    // PHP-FPM with Xdebug that starts later in the same change gets no signal before it can handle
    // one: the sync after the reload starts it.
    private func signalXdebug(of id: String, _ signal: Int32) async {
        if let line = ServiceID.phpLine(of: id) {
            await supervisor.signal(ServiceID.xdebug(line: line), signal)
        }
    }

    // Writes a configuration file and the files of custom lines that it includes, and checks them
    // together. When the check refuses them, each file gets its old content back and a new file of
    // lines goes. So a running server keeps working, also after a restart. After a good check, a
    // file of lines that no site uses goes.
    private func writeChecked(_ contents: String, to file: URL, lines: [URL: String], in linesFolder: URL, check: () throws -> Void) throws {
        let previous = try? Data(contentsOf: file)
        let previousLines = lines.keys.map { (file: $0, data: try? Data(contentsOf: $0)) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: linesFolder, withIntermediateDirectories: true)

        for (linesFile, text) in lines {
            _ = try Self.writeIfChanged(text, to: linesFile)
        }

        try Data(contents.utf8).write(to: file, options: .atomic)

        do {
            try check()
        } catch {
            // Without an old file the new file stays. Then the files that it includes stay too.
            guard let previous else {
                throw error
            }

            try? previous.write(to: file, options: .atomic)

            for (linesFile, data) in previousLines {
                if let data {
                    try? data.write(to: linesFile, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: linesFile)
                }
            }

            throw error
        }

        Self.removeFiles(in: linesFolder, except: Set(lines.keys.map(\.lastPathComponent)))
    }

    private static func removeFiles(in folder: URL, except kept: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []

        for name in names where !kept.contains(name) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    // A folder that only some programs add to PHP_INI_SCAN_DIR, for example coverage.d. Without an
    // ini the folder goes. The result says if the ini changed. Only the PHP-FPM with Xdebug reads
    // such a folder, xdebug.d.
    @discardableResult
    static func writeScanFolder(named name: String, iniName: String, ini: String?, in folder: URL) throws -> Bool {
        let scanFolder = folder.appending(path: name, directoryHint: .isDirectory)

        guard let ini else {
            try? FileManager.default.removeItem(at: scanFolder)
            return false
        }

        try FileManager.default.createDirectory(at: scanFolder, withIntermediateDirectories: true)
        return try writeIfChanged(ini, to: scanFolder.appending(path: iniName))
    }

    static func writeIfChanged(_ contents: String, to file: URL) throws -> Bool {
        if (try? String(contentsOf: file, encoding: .utf8)) == contents {
            return false
        }

        try Data(contents.utf8).write(to: file, options: .atomic)
        return true
    }

    // Without contents the file goes. The result says if the contents changed.
    static func writeOrRemove(_ contents: String?, to file: URL) throws -> Bool {
        guard let contents else {
            try? FileManager.default.removeItem(at: file)
            return false
        }

        return try writeIfChanged(contents, to: file)
    }

    private static func check(_ program: URL, _ arguments: [String], server: WebServer) throws {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try ProcessLaunch.run(process)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw ConfigCheckFailure(server: server, output: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

// The commands for sites and parked folders.
extension NexusEngine {
    func siteInfo() async -> [SiteInfo] {
        await siteList().sites
    }

    func siteList() async -> SiteList {
        let state = await stateStore.current()
        let resolved = resolvedSites(state)
        let installed = await installer.installedRuntimes()
        let nodeLines = installed.filter { $0.name == "node" }.map(\.line)
        let layout = Self.layout(state.siteLayout, sites: resolved.map(\.site), state: state)
        var groups: [String: String] = [:]

        for case .group(let name, let hosts) in layout {
            for host in hosts {
                groups[host] = name
            }
        }

        let hasRepositories = resolved.contains { ProjectFolder.repository(of: $0.site) != nil }
        let git = hasRepositories ? await GitTool.executable() : nil
        let workspaces = workspaceSites(state, resolved: resolved.map(\.site))
        let appPorts = appPortsByHost(state, sites: resolved.map(\.site))
        let layouts = SiteLayout.of(resolved.map(\.site))
        var sites: [SiteInfo] = []

        for (site, parked) in resolved {
            let key = ProjectFolder.workspaceKey(of: site)
            let owner = Self.processOwner(key: key, workspace: nil)
            let nodeProject = site.kind == .node ? site.nodeProject : nil
            let siteLayout = layouts[site.host] ?? SiteLayout(of: site)
            let problems = (processProblems[owner] ?? []) + devServerProblems(ofKey: key)

            sites.append(SiteInfo(
                hosts: site.hosts,
                folder: Self.displayPath(site.folder),
                documentRoot: Self.displayPath(siteLayout.documentRoot),
                php: site.php,
                server: site.server,
                parked: parked,
                url: Self.url(for: site.host, in: state),
                group: groups[site.host],
                parkedFolder: Self.parkedFolder(of: site, in: state.parked).map { Self.displayPath($0.folder) },
                problem: Self.problem(of: site, installed: installed, layout: siteLayout) ?? applyProblem(of: site, appPorts: appPorts, noticeHosts: [], layout: siteLayout),
                projectNode: site.node == nil ? NodeLines.choose(hint: nodeHint(of: site.folder), installed: nodeLines) : nil,
                nodeSetting: site.node,
                automaticWorkspaces: site.automaticWorkspaces ?? true,
                workspaces: workspaceInfo(key: key, sitesOfRecord: workspaces.sitesOfRecord, conflicts: workspaces.conflicts, noticeHosts: workspaces.noticeHosts, layouts: layouts, installed: installed, state: state, appPorts: appPorts),
                workspaceProblem: ProjectFolder.repository(of: site) != nil && git == nil ? GitTool.missing : databaseRemovalProblem(ofSite: key, in: state),
                workspaceKeys: site.workspaceKeys,
                workspaceCommands: Self.commands(of: [site]),
                backgroundCommands: site.backgroundCommands,
                workspaceProcesses: site.runsWorkspaceProcesses,
                mainProcesses: site.runsMainProcesses,
                processProblems: problems.isEmpty ? nil : problems,
                runsAs: site.kind,
                command: site.command,
                address: site.address,
                projectCommand: nodeProject?.command,
                framework: nodeProject?.framework,
                app: site.kind == .node ? appInfo(owner: owner, port: state.appPorts[key], host: site.host) : nil,
                projectType: site.kind == .php ? siteLayout.projectType : nil,
                workspaceDatabases: site.workspaceDatabases,
                workspaceSeeders: site.runsWorkspaceSeeders,
                migrationCommand: nodeProject?.migrationCommand,
                documentRootSetting: site.documentRootFolder,
                removalCommands: site.removalCommands,
                workspaceFiles: site.workspaceFiles,
                workspaceDump: site.workspaceDump,
                workspaceDumpURLs: site.workspaceDumpURLs,
                workspaceDumpCheck: shownDumpCheck(of: site),
                workspaceDumpChecking: dumpCheckProgress[site.host],
                nginxLines: site.nginxLines,
                apacheLines: site.apacheLines,
                devServer: site.kind == .php ? devServerInfo(owner: owner) : nil,
                share: activeOrLastShare(host: site.host, in: state).map(shareInfo)
            ))
        }

        return SiteList(sites: sites, layout: layout, parkedFolders: state.parked.map { Self.displayPath($0.folder) }, defaults: state.siteDefaults, tld: state.tld, newWorkspaceDatabases: state.workspaceSettings.newWorkspaceDatabases, oldAfterDays: state.workspaceSettings.oldAfterDays, devServerStop: state.devServerStop, stopIdleAfter: state.workspaceSettings.stopIdleAfter, shareDefaults: state.shareDefaults, ownDomain: ownDomainInfo(state))
    }

    // A site that the layout does not name yet comes at the end, in the order that the user added
    // it. A site of a parked folder shows in that folder, so it is in the layout only in a group.
    static func layout(_ stored: [SiteLayoutEntry], sites: [Site], state: EngineState) -> [SiteLayoutEntry] {
        let outside = state.sites.filter { parkedFolder(of: $0, in: state.parked) == nil }.map(\.host)
        return stored.normalized(hosts: Set(sites.map(\.host)), outside: outside)
    }

    static func parkedFolder(of site: Site, in parked: [ParkedFolder]) -> ParkedFolder? {
        let parent = displayPath(site.folder.deletingLastPathComponent())
        return parked.first { displayPath($0.folder) == parent }
    }

    // The path of a folder without the / at the end, so that two names of one folder compare as
    // equal.
    static func displayPath(_ folder: URL) -> String {
        RealPath.trimmed(folder.standardizedFileURL.path(percentEncoded: false))
    }

    // A group needs a name, and a host can be in one place only. The app sends the whole layout
    // after each change, so nexusd only checks it.
    func setSiteLayout(_ layout: [SiteLayoutEntry]) async throws -> String {
        var groups: Set<String> = []
        var hosts: Set<String> = []
        var checked: [SiteLayoutEntry] = []

        for entry in layout {
            switch entry {
            case .site(let host):
                guard hosts.insert(host).inserted else {
                    throw RuntimeError.unsupported("\(host) is in the order of the sites two times.")
                }
                checked.append(entry)
            case .group(let rawName, let members):
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)

                guard !name.isEmpty else {
                    throw RuntimeError.unsupported("A group needs a name.")
                }

                guard groups.insert(name.lowercased()).inserted else {
                    throw RuntimeError.unsupported("There is a group \(name) already.")
                }

                for host in members where !hosts.insert(host).inserted {
                    throw RuntimeError.unsupported("\(host) is in the order of the sites two times.")
                }

                checked.append(.group(name: name, hosts: members))
            }
        }

        try await stateStore.update { $0.siteLayout = checked }
        return "Nexus keeps the new order of the sites."
    }

    // The defaults apply to the sites that come after the change (D59). Only a changed version
    // must be installed. The app and nexus site defaults send the stored versions back with each
    // change. A stored version can be removed later.
    func setSiteDefaults(_ requested: SiteDefaults) async throws -> String {
        let current = await stateStore.current().siteDefaults
        var defaults = requested

        if let php = defaults.php, php != current.php {
            guard await runtime(named: "php", line: php) != nil else {
                throw RuntimeError.unsupported("PHP \(php) is not installed. Run: nexus install php \(php)")
            }
        }

        if let node = defaults.node, node != current.node {
            defaults.node = try await nodeLine(node)
        }

        if let php = defaults.wordPress?.php, php != current.forWordPress.php {
            guard await runtime(named: "php", line: php) != nil else {
                throw RuntimeError.unsupported("PHP \(php) is not installed. Run: nexus install php \(php)")
            }
        }

        try await stateStore.update { $0.siteDefaults = defaults }
        return "\(defaults.summary) The sites that exist do not change."
    }

    // settings holds the Node line, the runsAs, the command and the address of the new site. Without
    // runsAs, the files of the folder decide the kind (D67).
    func addSite(folder path: String, host: String?, aliases: [String], php: String?, server: WebServer?, group: String? = nil, settings: SiteChange = SiteChange()) async throws -> String {
        let folder = try Self.validatedFolder(path)
        let state = await stateStore.current()
        let host = try HostName.validated(host ?? "\(HostName.label(from: folder.lastPathComponent)).\(state.tld)")
        let group = group?.trimmingCharacters(in: .whitespacesAndNewlines)

        if state.sites.contains(where: { $0.host == host }) {
            throw RuntimeError.unsupported("\(host) exists already. Change it with: nexus site edit \(host)")
        }

        var site = Site(host: host, folder: folder, aliases: try aliases.map { try HostName.validatedAlias($0, tld: state.tld) }, php: "", server: server ?? state.siteDefaults.server, node: await defaultNodeLine(), runsAs: SiteKind.detected(in: folder))
        try applyKind(settings, to: &site, state: state)

        if let node = settings.node {
            site.node = try await nodeLine(node)
        }

        if let workspaceDatabases = settings.workspaceDatabases {
            guard workspaceDatabases != .dump else {
                throw RuntimeError.unsupported("Add the site first. Then choose its dump file with: nexus site edit \(site.host) --workspace-databases dump --workspace-dump ~/Dumps/shop.sql.gz")
            }

            site.workspaceDatabases = workspaceDatabases.kind
        }

        let defaults = await wordPressDefaults(for: site)
        var composerNote: String?
        site.server = server ?? defaults.server ?? site.server

        if php == nil, site.kind == .php {
            (site.php, composerNote) = try await newSitePHPLine(for: site, preferred: defaults.php)
        } else {
            site.php = try await phpLine(php ?? defaults.php, for: site.kind)
        }

        try checkUnique(site, in: state)

        let added = site

        return try await siteMessage(added, warnings: (composerNote.map { [$0] } ?? []) + changeWeb { state in
            state.sites.append(added)

            if let group, !group.isEmpty {
                state.siteLayout = state.siteLayout.moving(host, toGroup: group)
            }
        })
    }

    // Changes the state and applies it to the web servers. When that fails, the sites and the
    // web settings go back to what they were, so a site that cannot run does not stay behind. A
    // change of a setting starts and stops no service (see WebChange).
    func changeWeb(_ kind: WebChange = .sites, _ change: @Sendable (inout EngineState) -> Void) async throws -> [String] {
        let previous = await stateStore.current()
        try await stateStore.update(change)

        do {
            return try await applyWeb(kind)
        } catch {
            try? await stateStore.update { state in
                state.tld = previous.tld
                state.sites = previous.sites
                state.parked = previous.parked
                state.siteLayout = previous.siteLayout
                state.lanAccess = previous.lanAccess
                state.apacheModules = previous.apacheModules
                state.nginxModules = previous.nginxModules
                state.ports = previous.ports
            }
            _ = try? await applyWeb(kind)
            throw error
        }
    }

    func removeSite(_ host: String) async throws -> String {
        let state = await stateStore.current()

        guard state.sites.contains(where: { $0.host == host }) else {
            if let parked = resolvedSites(state).first(where: { $0.site.host == host && $0.parked }) {
                throw RuntimeError.unsupported("\(host) comes from the parked folder \(parked.site.folder.deletingLastPathComponent().path(percentEncoded: false)). Remove the subfolder, or run: nexus unpark")
            }
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        // A project in a parked folder stays a site with the settings of the folder. So it keeps its
        // place in a group.
        var withoutSite = state
        withoutSite.sites.removeAll { $0.host == host }
        let staysParked = resolvedSites(withoutSite).contains { $0.site.host == host }

        let warnings = try await changeWeb { state in
            state.sites.removeAll { $0.host == host }

            if !staysParked {
                state.siteLayout = state.siteLayout.moving(host, toGroup: nil)
                state.wordPressURLChanges[host] = nil
            }
        }
        return (["\(host) is removed."] + warnings).joined(separator: "\n")
    }

    // A path that each workspace gets already, such as vendor, does not refuse the other values of
    // the change. It stays out of the list with a note.
    static func chosenWorkspaceFiles(_ values: [String]) throws -> (files: [String], automatic: [String]) {
        var files: [String] = []
        var automatic: [String] = []

        for value in values where !value.trimmingCharacters(in: .whitespaces).isEmpty {
            do {
                files.append(try Site.workspaceFile(value))
            } catch WorkspaceFileError.automatic(let path) {
                automatic.append(path)
            }
        }

        return (distinct(files), distinct(automatic))
    }

    // A parked site gets an added site with the same host, so its new settings stay. An added
    // site keeps its place in the list, so its place in the sidebar does not change.
    func editSite(_ host: String, change: SiteChange) async throws -> String {
        let state = await stateStore.current()
        var site = try resolvedSite(host, in: state)
        let kindBefore = site.kind
        var automaticFiles: [String] = []

        // One refused value stops the whole change. The message says so, because a command or the
        // app can send more values than the one that the message names.
        do {
            if let php = change.php {
                site.php = try await phpLine(php)
            }
            if let server = change.server {
                site.server = server
            }
            if let aliases = change.aliases {
                site.aliases = try aliases.map { try HostName.validatedAlias($0, tld: state.tld) }
            }
            if let node = change.node {
                site.node = try await nodeLine(node)
            }
            if let automaticWorkspaces = change.automaticWorkspaces {
                site.automaticWorkspaces = automaticWorkspaces
            }
            if let workspaceKeys = change.workspaceKeys {
                if let wrong = workspaceKeys.first(where: { !$0.hasValidName }) {
                    throw RuntimeError.unsupported("\(wrong.key) is not a valid env key. Use letters, digits and underscores, for example SCOUT_PORT.")
                }

                site.workspaceKeys = workspaceKeys
            }
            if let workspaceCommands = change.workspaceCommands {
                site.workspaceCommands = Self.uniqueCommands(workspaceCommands)
            }
            if let backgroundCommands = change.backgroundCommands {
                site.backgroundCommands = Self.uniqueCommands(backgroundCommands)
            }
            if let workspaceProcesses = change.workspaceProcesses {
                site.workspaceProcesses = workspaceProcesses
            }
            if let mainProcesses = change.mainProcesses {
                site.mainProcesses = mainProcesses
            }
            if let workspaceDump = change.workspaceDump {
                site.workspaceDump = try Self.workspaceDumpPath(workspaceDump)
            }
            if let workspaceDumpURLs = change.workspaceDumpURLs {
                site.workspaceDumpURLs = try Self.liveURLs(workspaceDumpURLs)
            }
            if let workspaceDatabases = change.workspaceDatabases {
                site.workspaceDatabases = workspaceDatabases.kind
            }
            if site.workspaceDatabases == .dump {
                guard site.workspaceDump != nil else {
                    throw RuntimeError.unsupported("Choose the dump file first, for example: nexus site edit \(host) --workspace-dump ~/Dumps/shop.sql.gz")
                }
            }
            if let workspaceSeeders = change.workspaceSeeders {
                site.workspaceSeeders = workspaceSeeders
            }
            if let removalCommands = change.removalCommands {
                site.removalCommands = Self.uniqueCommands(removalCommands)
            }
            if let workspaceFiles = change.workspaceFiles {
                let chosen = try Self.chosenWorkspaceFiles(workspaceFiles)
                automaticFiles = chosen.automatic

                // Only automatic paths are no reason to empty the list. --no-workspace-files does that.
                if !chosen.files.isEmpty || chosen.automatic.isEmpty {
                    site.workspaceFiles = chosen.files
                }
            }
            if let documentRoot = change.documentRoot {
                site.documentRootFolder = try Site.documentRootFolder(documentRoot, in: site.folder)
            }

            try applyKind(change, to: &site, state: state)

            // A site that came as a Node.js app or a proxy site can have no PHP version yet.
            if site.kind == .php, site.php.isEmpty {
                site.php = try await newSitePHPLine(for: site, preferred: nil).line
            }

            try checkUnique(site, in: state)
        } catch {
            // A message can end with a command, so this sentence comes first.
            throw RuntimeError.unsupported("Nexus saved none of these changes. \(ErrorText.plain(error))")
        }

        let edited = site
        let store: @Sendable (inout EngineState) -> Void = { state in
            Self.changeOrAdd(edited, in: &state) { site in site = edited }
        }

        // The Node line, the command and the workspace settings change no server. So they need no
        // new web configuration.
        let changesProcesses = change.backgroundCommands != nil || change.workspaceProcesses != nil || change.mainProcesses != nil || change.command != nil
        let changesDatabases = change.workspaceDatabases != nil || change.workspaceSeeders != nil || change.workspaceDump != nil || change.workspaceDumpURLs != nil
        let hasSetting = change.node != nil || change.automaticWorkspaces != nil || change.workspaceKeys != nil || change.workspaceCommands != nil || change.removalCommands != nil || change.workspaceFiles != nil || changesProcesses || changesDatabases
        let changesServers = change.php != nil || change.server != nil || change.aliases != nil || change.address != nil || change.documentRoot != nil || edited.kind != kindBefore
        let onlySettings = hasSetting && !changesServers
        var notes: [String] = []

        do {
            notes = onlySettings ? [] : try await changeWeb(.sites, store)
        } catch let failure as ConfigCheckFailure {
            throw await storedLinesRefusal(failure, host: host) ?? failure
        }

        if onlySettings {
            try await stateStore.update(store)
        }

        if let node = change.node {
            let used = node == NodeLines.fromProject ? "the Node version of the project" : "Node \(node)"
            notes.insert("nexus node and nexus npm use \(used) in its folder.", at: 0)
        }

        if !automaticFiles.isEmpty {
            notes.insert("Each workspace gets \(EnglishList.joined(automaticFiles)) already, so Nexus left \(automaticFiles.count == 1 ? "it" : "them") out of the files for workspaces. Nexus writes .env itself, and it clones vendor and node_modules.", at: 0)
        }

        let changesKind = edited.kind != kindBefore

        // A new {port:<name>} needs a port from a setup, and {port:reverb} also changes the .env. A
        // Node.js app needs {port:app} in each workspace.
        if change.workspaceKeys != nil || change.workspaceFiles != nil || change.aliases != nil || change.backgroundCommands != nil || change.command != nil || changesKind {
            try await setUpWorkspacesAgain(keys: [ProjectFolder.workspaceKey(of: edited)], settles: true)
        }

        // The plan of the main checkout comes from a probe with the PHP of a PHP site.
        if change.php != nil || changesKind {
            mainProcessPlans[ProjectFolder.workspaceKey(of: edited)] = nil
            mainDevServerPlans[ProjectFolder.workspaceKey(of: edited)] = nil
        }

        if change.php != nil || change.mainProcesses != nil || changesKind {
            mainProbeFailures[ProjectFolder.workspaceKey(of: edited)] = nil
        }

        if change.automaticWorkspaces != nil {
            notes.append(await workspaceNote(for: edited))
        }

        if change.workspaceDatabases != nil {
            notes.append(await workspaceDatabaseNote(for: edited))
        }

        // A WordPress dump gets its check at once, so the first workspace does not wait for it.
        if changesDatabases, edited.workspaceDatabases == .dump, edited.workspaceDump != nil, PHPProject.type(of: edited).isWordPress {
            checkWordPressDumpSoon(edited.host)
        }

        return await siteMessage(edited, warnings: notes)
    }

    private func workspaceDatabaseNote(for site: Site) async -> String {
        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site).filter { ProjectFolder.workspaceKey(of: $0) == ProjectFolder.workspaceKey(of: site) }
        let kind = Self.newWorkspaceDatabases(of: sites, settings: state.workspaceSettings)

        return "A new workspace gets: \(kind.displayName.lowercased()). A workspace that exists keeps its databases."
    }

    private func workspaceNote(for site: Site) async -> String {
        guard site.kind != .proxy else {
            return "A proxy site gets no workspaces, because each workspace would go to the same server."
        }

        let key = ProjectFolder.workspaceKey(of: site)
        let sites = resolvedSites(await stateStore.current()).map(\.site)
        let createsWorkspaces = sites.contains { ProjectFolder.workspaceKey(of: $0) == key && $0.createsWorkspaces }

        return createsWorkspaces ? "A new worktree gets a workspace." : "A new worktree gets no workspace."
    }

    func park(folder path: String, php: String?, server: WebServer?) async throws -> String {
        let folder = try Self.validatedFolder(path)
        let state = await stateStore.current()

        if state.parked.contains(where: { $0.folder.standardizedFileURL == folder.standardizedFileURL }) {
            throw RuntimeError.unsupported("\(folder.path(percentEncoded: false)) is parked already.")
        }

        let parked = ParkedFolder(folder: folder, php: try await phpLine(php), server: server ?? state.siteDefaults.server, node: await defaultNodeLine())
        let warnings = try await changeWeb { $0.parked.append(parked) }
        await watchParkedFolders()
        let hosts = parked.sites(tld: state.tld).map(\.host)
        return (["\(folder.path(percentEncoded: false)) is parked. Its \(Count.text(hosts.count, "site")): \(hosts.joined(separator: ", ")). A new folder in it becomes a site too."] + warnings).joined(separator: "\n")
    }

    func unpark(folder path: String) async throws -> String {
        let folder = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL

        guard await stateStore.current().parked.contains(where: { $0.folder.standardizedFileURL == folder }) else {
            throw RuntimeError.unsupported("\(folder.path(percentEncoded: false)) is not parked.")
        }

        let warnings = try await changeWeb { $0.parked.removeAll { $0.folder.standardizedFileURL == folder } }
        await watchParkedFolders()
        return (["\(folder.path(percentEncoded: false)) is not parked now."] + warnings).joined(separator: "\n")
    }

    // nexusd watches each parked folder, also without the app (D62). A new, removed or renamed
    // project, or a new public folder in a project, changes the sites. A change deeper in a
    // project, for example in vendor, does not.
    func watchParkedFolders() async {
        let folders = await stateStore.current().parked.map(\.folder)
        let watched = Set(folders.map(RealPath.of))

        parkedWatcher?.stop()
        parkedWatcher = FolderWatcher(folders: folders) { [weak self] changed in
            let matters = changed.contains { path in
                let folder = RealPath.trimmed(path)
                return watched.contains(folder) || watched.contains((folder as NSString).deletingLastPathComponent)
            }

            if matters {
                Task { await self?.parkedFoldersChanged() }
            }
        }
    }

    // FSEvents also reports a change that gives the same sites, for example a new file in a
    // project. Then nothing happens. A change that waits for its turn while nexusd shuts down or
    // uninstalls starts nothing. Shutdown removes the watch first, and uninstall sets its flag
    // first.
    private func parkedFoldersChanged() async {
        let changed = (try? await serialWeb { try await self.applyParkedSites() }) ?? true

        if changed {
            sitesChanged()
        }
    }

    private func applyParkedSites() async throws -> Bool {
        guard parkedWatcher != nil else {
            return false
        }

        return try await applySitesIfChanged()
    }

    // Returns false when the sites stay the same.
    func applySitesIfChanged() async throws -> Bool {
        guard !uninstalling, webSignature(await stateStore.current()) != appliedSites else {
            return false
        }

        do {
            try await applyWeb(.automatic)
        } catch {
            automaticWebFailure = ErrorText.plain(error)
            throw error
        }

        return true
    }

    // Nobody waits for an automatic change. So a failure shows at the site that it left out.
    func applyProblem(of site: Site, appPorts: [String: Int], noticeHosts: Set<String>, layout: SiteLayout?) -> String? {
        guard let automaticWebFailure, appliedSites?.contains(Self.signature(of: [site], appPorts: appPorts, noticeHosts: noticeHosts, layouts: layout.map { [site.host: $0] } ?? [:])[0]) != true else {
            return nil
        }

        return "The web configuration did not change. \(automaticWebFailure)"
    }

    private func webSignature(_ state: EngineState) -> [String] {
        let ownSites = resolvedSites(state).map(\.site)
        let workspaces = workspaceSites(state, resolved: ownSites)
        let sites = ownSites + workspaces.sites
        return Self.signature(of: sites, appPorts: appPortsByHost(state, sites: ownSites), noticeHosts: workspaces.noticeHosts, layouts: SiteLayout.of(sites))
    }

    func lan(_ enabled: Bool?) async throws -> String {
        if let enabled {
            _ = try await changeWeb(.setting) { $0.lanAccess = enabled }
        }

        return await stateStore.current().lanAccess
            ? "Other devices on the network can open the sites."
            : "Only this Mac can open the sites. Other devices get a 403."
    }

    private func siteMessage(_ site: Site, warnings: [String]) async -> String {
        let url = await url(for: site.host)
        let summary = switch site.kind {
        case .php:
            "\(url) runs on \(site.server.displayName) with PHP \(site.php). Folder: \(site.documentRoot.path(percentEncoded: false))"
        case .node:
            "\(url) runs the Node.js app in \(site.folder.path(percentEncoded: false)) with \(site.command ?? site.nodeProject?.command ?? "no command, because package.json has no dev or start script")."
        case .proxy:
            "\(url) sends its requests to \(site.address ?? "")."
        }

        return ([summary] + warnings).joined(separator: "\n")
    }

    // A new WordPress site gets the WordPress values of Settings > Sites, by default Apache and
    // PHP 8.4, when they are installed (owner, 2026-11-06). A choice in the request wins.
    func wordPressDefaults(for site: Site) async -> (server: WebServer?, php: String?) {
        guard PHPProject.type(of: site).isWordPress else {
            return (nil, nil)
        }

        let installed = await installer.installedRuntimes()

        return await stateStore.current().siteDefaults.forWordPress.installed(
            phpLines: installed.filter { $0.name == "php" }.map(\.line),
            hasApache: Self.newest("httpd", in: installed) != nil
        )
    }

    // A PHP site without a chosen PHP gets the PHP that its Composer project allows (decision 22 of
    // group 12). Without a PHP that fits, the site keeps the preferred PHP, and the note says why.
    private func newSitePHPLine(for site: Site, preferred: String?) async throws -> (line: String, note: String?) {
        let line = try await phpLine(preferred)
        let folder = URL(filePath: ProjectFolder.projectFolder(of: site), directoryHint: .isDirectory)
        let installed = await installer.installedRuntimes()

        guard var choice = composerPHP(in: folder, installed: installed, preferred: line) else {
            return (line, nil)
        }

        // nexusd reads the list of packages at its first check for updates. Before that, a PHP that
        // Nexus offers looks like no PHP of Nexus.
        if choice.fit == .none, lastManifest == nil {
            _ = try? await manifest()
            choice = composerPHP(in: folder, installed: installed, preferred: line) ?? choice
        }

        switch choice.fit {
        case .installed:
            return (choice.line, nil)
        case .afterInstall(let other):
            return (line, "\(choice.reason). No installed PHP fits. So \(site.host) gets PHP \(line). Install PHP \(other) with: nexus install php \(other). Then run: nexus site edit \(site.host) --php \(other)")
        case .none:
            return (line, "\(choice.reason). Nexus has no PHP that fits. So \(site.host) gets PHP \(line).")
        }
    }

    // A Node.js app or a proxy site keeps a PHP version for a later change to a PHP site. It needs no
    // installed PHP now, and it then gets none.
    private func phpLine(_ requested: String?, for kind: SiteKind) async throws -> String {
        guard kind == .php || requested != nil else {
            return (try? await phpLine(nil)) ?? ""
        }

        return try await phpLine(requested)
    }

    // Without a request, a new site gets the PHP version of the defaults (D59). A default that is
    // not installed anymore gives the newest version, so a new project in a parked folder still
    // becomes a site.
    func phpLine(_ requested: String?) async throws -> String {
        try Self.phpLine(requested, installed: await installer.installedRuntimes(), defaults: await stateStore.current().siteDefaults, newestOffered: newestPHPLine)
    }

    static func phpLine(_ requested: String?, installed runtimes: [InstalledRuntime], defaults: SiteDefaults, newestOffered: String) throws -> String {
        let installed = runtimes.filter { $0.name == "php" }.map(\.line)

        if let requested {
            guard installed.contains(requested) else {
                throw RuntimeError.unsupported("PHP \(requested) is not installed. Run: nexus install php \(requested)")
            }
            return requested
        }

        if let preferred = defaults.php, installed.contains(preferred) {
            return preferred
        }

        guard let newest = VersionLine.newest(installed) else {
            throw RuntimeError.unsupported("No PHP version is installed. Run: nexus install php \(newestOffered)")
        }

        return newest
    }

    // A command runs one time for a workspace, so a second row with that text would do nothing.
    private static func uniqueCommands(_ commands: [String]) -> [String] {
        distinct(commands.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    // The kind of a site and the values that it needs (D67). A command or an address does not
    // change the kind, so a change of the command cannot stop a PHP site.
    private func applyKind(_ change: SiteChange, to site: inout Site, state: EngineState) throws {
        if let command = change.command {
            site.command = try Self.appCommand(command)
        }

        if let address = change.address {
            site.address = try ProxyAddress.validated(address)
        }

        if let runsAs = change.runsAs {
            site.runsAs = runsAs
        }

        if change.command != nil, site.kind != .node {
            throw RuntimeError.unsupported("Only a Node.js app has a command. Add --runs-as node.")
        }

        if change.address != nil, site.kind != .proxy {
            throw RuntimeError.unsupported("Only a proxy site has an address. Add --runs-as proxy.")
        }

        guard site.kind == .proxy else {
            return
        }

        guard let address = site.address else {
            throw RuntimeError.unsupported("A proxy site needs the address of its server, for example: --address 3000")
        }

        let nginxPorts = [state.ports[ServiceCatalog.httpPortKey] ?? 80, state.ports[ServiceCatalog.httpsPortKey] ?? 443]

        if let port = ProxyAddress.portOnThisMac(of: address), nginxPorts.contains(port) {
            throw RuntimeError.unsupported("nginx of Nexus listens on port \(port). So a proxy to \(address) sends each request back to nginx. Use the port of your own server.")
        }
    }

    // A command of Site.commandFromProject gives the script of package.json again.
    static func appCommand(_ text: String) throws -> String? {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard command != Site.commandFromProject else {
            return nil
        }

        guard !command.isEmpty, !command.contains(where: \.isNewline) else {
            throw RuntimeError.unsupported("A command is one line, for example npm run dev. Use \(Site.commandFromProject) for the script of package.json.")
        }

        return command
    }

    private func checkUnique(_ site: Site, in state: EngineState) throws {
        let others = resolvedSites(state).filter { $0.site.host != site.host }.flatMap(\.site.hosts)

        if let taken = site.hosts.first(where: others.contains) {
            throw RuntimeError.unsupported("\(taken) belongs to another site already.")
        }
    }

    static func validatedFolder(_ path: String) throws -> URL {
        let folder = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
        var isDirectory: ObjCBool = false

        guard folder.path(percentEncoded: false).hasPrefix("/"),
              FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw RuntimeError.unsupported("\(path) is not a folder.")
        }

        try WebConfigPath.validate(folder)
        return folder
    }
}

// The extension and module toggles (D25, D27).
extension NexusEngine {
    func extensionToggles(line: String) async throws -> [Toggle] {
        guard let runtime = await runtime(named: "php", line: line) else {
            throw RuntimeError.unsupported("PHP \(line) is not installed.")
        }

        return Self.extensionToggles(line: line, available: toggleNames(of: runtime), state: await stateStore.current())
    }

    // A switch shows what loads. An extension that another one needs loads also when the state
    // does not name it, for example igbinary in a state from before the dependencies.
    // An extension of the packages of Nexus that this PHP version does not have shows as a locked
    // switch.
    static func extensionToggles(line: String, available: Set<String>, state: EngineState) -> [Toggle] {
        let loaded = Set(PHPConfig.extensionsToLoad(enabled: state.phpExtensions[line] ?? PHPConfig.defaultExtensions, available: available))

        return available.union(PHPConfig.packageExtensions).sorted().map { name in
            guard available.contains(name) else {
                return Toggle(name: name, enabled: false, required: false, help: ToggleHelp.phpExtensionNotAvailable(name, line: line), available: false)
            }

            return Toggle(name: name, enabled: loaded.contains(name), required: false, help: ToggleHelp.phpExtension(name))
        }
    }

    // The newest PHP version line of the manifest that nexusd read last, for a message such as
    // "Run: nexus install php 8.6".
    var newestPHPLine: String {
        VersionLine.newest(lastManifest?.manifest.packages.filter { $0.name == "php" }.map(\.line) ?? []) ?? "8.5"
    }

    // A change of a version file changes its modification date. So nexusd reads the files of a
    // site again only after such a change. A missing file has the date 0.
    func nodeHint(of folder: URL) -> NodeVersionHint? {
        let key = folder.path(percentEncoded: false)
        let stamp = NodeVersionFiles.names.map { name in
            let date = (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path(percentEncoded: false)))?[.modificationDate] as? Date
            return date?.timeIntervalSince1970 ?? 0
        }

        if let cached = nodeHintCache[key], cached.stamp == stamp {
            return cached.hint
        }

        let hint = NodeVersionFiles.hint(from: folder, upTo: folder)
        nodeHintCache[key] = (stamp, hint)
        return hint
    }

    // An install, a removal and a manual copy of a .so file all change the modification date of
    // its folder. So the names stay in the cache until that date changes. New names send the
    // service list again, also after a request that only reads.
    func toggleNames(of runtime: InstalledRuntime) -> Set<String> {
        let key = "\(runtime.folder.path(percentEncoded: false)) \(runtime.version)"
        let stamp = Self.toggleFolders(of: runtime).map { folder in
            let date = (try? FileManager.default.attributesOfItem(atPath: folder.path(percentEncoded: false)))?[.modificationDate] as? Date
            return "\(folder.lastPathComponent) \(date?.timeIntervalSince1970 ?? 0)"
        }
        let cached = toggleNameCache[key]

        if let cached, cached.stamp == stamp {
            return cached.names
        }

        let names: Set<String> = switch runtime.name {
        case "php": Self.phpExtensions(of: runtime).available
        case "httpd": Self.apacheModules(of: runtime)
        case "nginx": Self.nginxModules(of: runtime)
        default: []
        }

        toggleNameCache[key] = (stamp, names)

        if let cached, cached.names != names {
            servicesChanged()
        }

        return names
    }

    // A switch shows a name as on also when it loads because another name needs it. A change
    // keeps such a name on, as its switch shows.
    private static func shownOn(_ enabled: Set<String>, dependencies: ToggleDependencies, available: Set<String>) -> Set<String> {
        enabled.union(dependencies.loadOrder(enabled, available: available))
    }

    func setExtension(line: String, name: String, enabled: Bool) async throws -> String {
        guard let runtime = await runtime(named: "php", line: line) else {
            throw RuntimeError.unsupported("PHP \(line) is not installed.")
        }

        let available = toggleNames(of: runtime)

        guard available.contains(name) else {
            if PHPConfig.packageExtensions.contains(name) {
                throw RuntimeError.unsupported(ToggleHelp.phpExtensionNotAvailable(name, line: line))
            }

            throw RuntimeError.unsupported("PHP \(line) has no shared extension \(name). See: nexus ext \(line)")
        }

        if enabled, let missing = PHPConfig.dependencies.missing(for: name, available: available).first {
            throw RuntimeError.unsupported("\(name) needs \(missing). PHP \(line) has no shared extension \(missing).")
        }

        let current = Self.shownOn(await stateStore.current().phpExtensions[line] ?? PHPConfig.defaultExtensions, dependencies: PHPConfig.dependencies, available: available)
        let (updated, changed) = PHPConfig.dependencies.set(name, on: enabled, in: current)
        try await stateStore.update { $0.phpExtensions[line] = updated }

        if try await writePHPConfig(line: line, state: await stateStore.current()) {
            await signalPHP(line: line, SIGUSR2)
        }

        var message = "\(EnglishList.joined(changed.sorted())) \(enabled ? "on" : "off") for PHP \(line). Other PHP versions do not change."

        if enabled, let missing = SQLServerDriver.missingText(enabled: Set(changed)) {
            message += " \(missing)"
        }

        // The Xdebug switch changes the sockets of nginx and Apache and the PHP-FPM with Xdebug. A
        // web error without a relation to Xdebug does not stop the switch. nginx and Apache then
        // get the new sockets at their next good change.
        if changed.contains("xdebug") {
            do {
                _ = try await applyWeb(.setting)
            } catch {
                await syncXdebug(line: line)
                return "\(message) nginx and Apache did not change yet, so a debug request does not reach Xdebug: \(ErrorText.plain(error))"
            }
        }

        return message
    }

    func moduleToggles(_ server: WebServer) async throws -> [Toggle] {
        let runtime = try await webRuntime(server)
        return Self.moduleToggles(server, available: toggleNames(of: runtime), state: await stateStore.current())
    }

    // A switch shows what loads, as for the extensions. nginx shows its built-in modules first.
    // They are always on.
    static func moduleToggles(_ server: WebServer, available: Set<String>, state: EngineState) -> [Toggle] {
        switch server {
        case .apache:
            let loaded = Set(ApacheConfig.dependencies.loadOrder(state.apacheModules ?? ApacheConfig.defaultModules, available: available))
            return available.sorted().map {
                let required = ApacheConfig.requiredModules.contains($0)
                return Toggle(name: $0, enabled: required || loaded.contains($0), required: required, help: ToggleHelp.apacheModule($0))
            }
        case .nginx:
            let loaded = Set(NginxConfig.dependencies.loadOrder(state.nginxModules, available: available))
            let builtIn = NginxConfig.builtInModules.map { Toggle(name: $0, enabled: true, required: true, help: ToggleHelp.nginxModule($0)) }
            return builtIn + available.sorted().map {
                Toggle(name: $0, enabled: loaded.contains($0), required: false, help: ToggleHelp.nginxModule($0))
            }
        }
    }

    // A module that another module needs changes with it. So the answer can name more modules.
    func setModule(_ server: WebServer, name: String, enabled: Bool) async throws -> String {
        let runtime = try await webRuntime(server)
        let changed: [String]

        switch server {
        case .apache:
            guard !ApacheConfig.otherMPMs.contains(name) else {
                throw RuntimeError.unsupported("Apache loads only one MPM. Nexus uses mpm_event. So \(name) stays off.")
            }

            let available = toggleNames(of: runtime)

            guard available.contains(name) else {
                throw RuntimeError.unsupported("Apache has no module \(name). See: nexus module apache")
            }

            guard !ApacheConfig.requiredModules.contains(name) else {
                throw RuntimeError.unsupported("Apache needs \(name) behind nginx. So it cannot be turned off.")
            }

            if enabled, let missing = ApacheConfig.dependencies.missing(for: name, available: available).first {
                throw RuntimeError.unsupported("\(name) needs \(missing). Apache has no module \(missing).")
            }

            let current = Self.shownOn(await stateStore.current().apacheModules ?? ApacheConfig.defaultModules, dependencies: ApacheConfig.dependencies, available: available)
            let change = ApacheConfig.dependencies.set(name, on: enabled, in: current)
            changed = change.changed
            _ = try await changeWeb(.setting) { $0.apacheModules = change.enabled }
        case .nginx:
            guard !NginxConfig.builtInModules.contains(name) else {
                throw RuntimeError.unsupported("\(name) is part of nginx. Every site needs it. So it is always on.")
            }

            let available = toggleNames(of: runtime)

            guard available.contains(name) else {
                throw RuntimeError.unsupported("nginx has no module \(name). See: nexus module nginx")
            }

            if enabled, let missing = NginxConfig.dependencies.missing(for: name, available: available).first {
                throw RuntimeError.unsupported("\(name) needs \(missing). nginx has no module \(missing).")
            }

            let current = Self.shownOn(await stateStore.current().nginxModules, dependencies: NginxConfig.dependencies, available: available)
            let change = NginxConfig.dependencies.set(name, on: enabled, in: current)
            changed = change.changed
            try await changeAndRestartNginx { $0.nginxModules = change.enabled }
        }

        let names = EnglishList.joined(changed.sorted())
        return "\(names) \(changed.count == 1 ? "is" : "are") \(enabled ? "on" : "off") for \(server.displayName)."
    }

    private func webRuntime(_ server: WebServer) async throws -> InstalledRuntime {
        switch server {
        case .apache:
            guard let apache = await newestRuntime(named: "httpd") else {
                throw RuntimeError.unsupported("Apache is not installed. Run: nexus install httpd 2.4")
            }
            return apache
        case .nginx:
            guard let nginx = await newestRuntime(named: "nginx") else {
                throw RuntimeError.unsupported("nginx is not installed. Run: nexus install nginx 1.30")
            }
            return nginx
        }
    }

    func setWebPort(_ key: String, _ port: Int) async throws -> String {
        // A graceful restart moves Apache to the new port. nginx then reads the new port of Apache.
        if key == ServiceCatalog.apacheID {
            try await checkFree([key: port], of: ServiceCatalog.apacheID)
            _ = try await changeWeb(.setting) { $0.ports[key] = port }
            return "Apache uses port \(port) on 127.0.0.1."
        }

        try await setNginxPorts([key: port])
        return "nginx uses port \(port) for \(key.uppercased())."
    }

    func setNginxPorts(_ ports: [String: Int]) async throws {
        try await checkFree(ports, of: ServiceCatalog.nginxID)
        try await changeAndRestartNginx { $0.ports.merge(ports) { _, new in new } }
    }

    // While the service runs, a port that one of its changed keys has now is its own, so the others
    // can take it, for example in a swap. A stopped service can have a port that another app holds.
    private func checkFree(_ ports: [String: Int], of service: String) async throws {
        let current = await stateStore.current().ports
        let runs = await supervisor.state(of: service)?.isActive == true
        let held = runs ? Set(ports.keys.compactMap { current[$0] }) : []

        for port in ports.values.sorted() where !held.contains(port) && !PortInspector.isFree(port) {
            throw SupervisorError.portInUse(port: port, owner: PortInspector.owner(of: port))
        }
    }

    // nginx opens a new port and loads a dynamic module only at a start, not when it reads its
    // configuration again. When the change fails, the old ports and modules come back. nginx then
    // starts again with them when it ran before the change. This is also true when the failed
    // start stopped it.
    private func changeAndRestartNginx(_ change: @Sendable (inout EngineState) -> Void) async throws {
        let previous = await stateStore.current()
        let running = await supervisor.state(of: ServiceCatalog.nginxID)?.isActive == true
        try await stateStore.update(change)

        do {
            try await restartNginx(running: running)
        } catch {
            try? await stateStore.update { state in
                state.ports = previous.ports
                state.nginxModules = previous.nginxModules
            }
            try? await restartNginx(running: running)
            throw error
        }
    }

    private func restartNginx(running: Bool) async throws {
        _ = try await writeWebConfig()

        if running {
            try await supervisor.stop(ServiceCatalog.nginxID, cause: "a restart for new ports or modules")
            _ = try await startService(ServiceCatalog.nginxID)
        }
    }
}
