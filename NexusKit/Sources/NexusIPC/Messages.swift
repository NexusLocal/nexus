import Foundation
import NexusCore
import NexusRuntime
import NexusSupervisor

public enum NexusServiceID {
    public static let dns = "dns"
}

// The messages between the app, the CLI and nexusd. A nexusd that did not start again after an
// update of the app sends the old keys only. So each key that comes after step 6c is optional:
// Codable then reads a message without it. NexusEventFeedTests reads a message of step 6c.

// A site as the app and nexus site list show it. parked is true for a site that has no settings
// of its own. parkedFolder is the parked folder that holds the folder of the site, also when the
// site has its own settings. The problem says why the site does not run. projectNode is the Node
// line that the files of the project give (D21). nodeSetting is the line that the user chose for
// the site, or nil when the line of the project applies. nexusd reads the files of the project
// only for a site without a chosen line. runsAs is nil for a nexusd from before D67. command is
// the command that the user chose for a Node.js app, or nil for the script of package.json.
// projectCommand and framework come from package.json and the lock file, only for a Node.js app.
public struct SiteInfo: Codable, Sendable, Equatable {
    public let hosts: [String]
    public let folder: String
    public let documentRoot: String
    public let php: String
    public let server: WebServer
    public let parked: Bool
    public let url: String
    public let group: String?
    public let parkedFolder: String?
    public let problem: String?
    public let projectNode: NodeChoice?
    public let nodeSetting: String?
    public let automaticWorkspaces: Bool?
    public let workspaces: [WorkspaceInfo]?
    public let workspaceProblem: String?
    public let workspaceKeys: [WorkspaceEnvKey]?
    public let workspaceCommands: [String]?
    public let backgroundCommands: [String]?
    public let workspaceProcesses: Bool?
    public let mainProcesses: Bool?
    public let processProblems: [String]?
    public let runsAs: SiteKind?
    public let command: String?
    public let address: String?
    public let projectCommand: String?
    public let framework: NodeFramework?
    public let app: AppProcessInfo?
    // The type of a PHP site (Phase 4, 3a). nexusd of 0.1.1 sends none.
    public let projectType: PHPProjectType?
    // The choice of the databases of new workspaces. nil follows Settings > Workspaces.
    public let workspaceDatabases: WorkspaceDatabaseKind?
    public let workspaceSeeders: Bool?
    // The command of the migrations of a Node.js app, for an empty database of a workspace.
    public let migrationCommand: String?
    // The document root that the user chose, as a folder in the site folder. nil is automatic.
    public let documentRootSetting: String?
    // The commands that run in a workspace before Nexus removes it.
    public let removalCommands: [String]?
    // The paths that git ignores and that each workspace gets as a clone.
    public let workspaceFiles: [String]?
    // The dump file of the choice dump for new workspaces.
    public let workspaceDump: String?
    // WordPress: the added live URLs, the last check of the dump file, and the progress of a check
    // that runs now.
    public let workspaceDumpURLs: [String]?
    public let workspaceDumpCheck: WordPressDumpCheck?
    public let workspaceDumpChecking: WorkspaceDumpProgress?
    // The custom lines of the server block of nginx and of the VirtualHost of Apache (owner,
    // 2026-11-14). A PHP site uses the lines of its webserver.
    public let nginxLines: [String]?
    public let apacheLines: [String]?
    // The dev server of the main checkout of a Laravel site (owner, 2026-11-15).
    public let devServer: DevServerInfo?
    // share is the public link of the main checkout (group 4). A nexusd from before 4b sends none.
    public let share: ShareInfo?

    public init(
        hosts: [String],
        folder: String,
        documentRoot: String,
        php: String,
        server: WebServer,
        parked: Bool,
        url: String,
        group: String? = nil,
        parkedFolder: String? = nil,
        problem: String? = nil,
        projectNode: NodeChoice? = nil,
        nodeSetting: String? = nil,
        automaticWorkspaces: Bool? = nil,
        workspaces: [WorkspaceInfo]? = nil,
        workspaceProblem: String? = nil,
        workspaceKeys: [WorkspaceEnvKey]? = nil,
        workspaceCommands: [String]? = nil,
        backgroundCommands: [String]? = nil,
        workspaceProcesses: Bool? = nil,
        mainProcesses: Bool? = nil,
        processProblems: [String]? = nil,
        runsAs: SiteKind? = nil,
        command: String? = nil,
        address: String? = nil,
        projectCommand: String? = nil,
        framework: NodeFramework? = nil,
        app: AppProcessInfo? = nil,
        projectType: PHPProjectType? = nil,
        workspaceDatabases: WorkspaceDatabaseKind? = nil,
        workspaceSeeders: Bool? = nil,
        migrationCommand: String? = nil,
        documentRootSetting: String? = nil,
        removalCommands: [String]? = nil,
        workspaceFiles: [String]? = nil,
        workspaceDump: String? = nil,
        workspaceDumpURLs: [String]? = nil,
        workspaceDumpCheck: WordPressDumpCheck? = nil,
        workspaceDumpChecking: WorkspaceDumpProgress? = nil,
        nginxLines: [String]? = nil,
        apacheLines: [String]? = nil,
        devServer: DevServerInfo? = nil,
        share: ShareInfo? = nil
    ) {
        self.share = share
        self.devServer = devServer
        self.workspaceDump = workspaceDump
        self.workspaceDumpURLs = workspaceDumpURLs
        self.workspaceDumpCheck = workspaceDumpCheck
        self.workspaceDumpChecking = workspaceDumpChecking
        self.nginxLines = nginxLines
        self.apacheLines = apacheLines
        self.documentRootSetting = documentRootSetting
        self.removalCommands = removalCommands
        self.workspaceFiles = workspaceFiles
        self.hosts = hosts
        self.folder = folder
        self.documentRoot = documentRoot
        self.php = php
        self.server = server
        self.parked = parked
        self.url = url
        self.group = group
        self.parkedFolder = parkedFolder
        self.problem = problem
        self.projectNode = projectNode
        self.nodeSetting = nodeSetting
        self.automaticWorkspaces = automaticWorkspaces
        self.workspaces = workspaces
        self.workspaceProblem = workspaceProblem
        self.workspaceKeys = workspaceKeys
        self.workspaceCommands = workspaceCommands
        self.backgroundCommands = backgroundCommands
        self.workspaceProcesses = workspaceProcesses
        self.mainProcesses = mainProcesses
        self.processProblems = processProblems
        self.runsAs = runsAs
        self.command = command
        self.address = address
        self.projectCommand = projectCommand
        self.framework = framework
        self.app = app
        self.projectType = projectType
        self.workspaceDatabases = workspaceDatabases
        self.workspaceSeeders = workspaceSeeders
        self.migrationCommand = migrationCommand
    }

    // A WordPress site always gets a copy, because WordPress has no migrations. A proxy site and a
    // PHP site that is no Laravel application get no databases in a workspace (D54).
    public var offersEmptyDatabases: Bool {
        switch kind {
        case .node: true
        case .php: projectType == .laravel
        case .proxy: false
        }
    }

    // A WordPress site chooses between a copy and a dump file (owner, 2026-11-09).
    public var isWordPress: Bool {
        kind == .php && projectType?.isWordPress == true
    }

    public var node: String? {
        nodeSetting ?? projectNode?.line
    }

    public var kind: SiteKind {
        runsAs ?? .php
    }
}

// A database of a workspace, for `nexus workspace info` (D38).
public struct WorkspaceDatabaseInfo: Codable, Sendable, Hashable {
    public let name: String
    public let instance: String
    public let port: Int?

    public init(name: String, instance: String, port: Int?) {
        self.name = name
        self.instance = instance
        self.port = port
    }

    // A script reads this key in the JSON of nexus workspace info. So a port without a value is null.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(name, forKey: .name)
        try container.encode(instance, forKey: .instance)
        try container.encode(port, forKey: .port)
    }
}

// The Node.js app of a main checkout or of a workspace (D67). state is nil while nexusd does not
// run the app, for example while a workspace is in Preparing. log is the path of its log file.
// startsWithPage is true while the app waits for the first page (owner, 2026-11-15).
public struct AppProcessInfo: Codable, Sendable, Hashable {
    public let port: Int?
    public let command: String?
    public let state: ServiceState?
    public let log: String
    public let startsWithPage: Bool?

    public init(port: Int?, command: String?, state: ServiceState?, log: String, startsWithPage: Bool? = nil) {
        self.port = port
        self.command = command
        self.state = state
        self.log = log
        self.startsWithPage = startsWithPage
    }

    public var stateText: String {
        switch state {
        case .running(_, let since): "Running since \(since.formatted(date: .omitted, time: .shortened))"
        case .restarting(let attempt): "Starts again, attempt \(attempt)"
        case .failed: "Does not run"
        case .stopped, nil: startsWithPage == true ? "Starts with the first page" : "Not started"
        }
    }

    public var summary: String {
        "\(port.map { "port \($0)" } ?? "no port yet"), \(stateText.firstLetterLowercased)"
    }
}

// The dev server of a main checkout or a workspace (owner, 2026-11-15). command is the short name,
// for example npm run dev. port is the port of Nexus, or the port of a dev server outside Nexus.
public struct DevServerInfo: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        case waitsForPage = "waits_for_page"
        case runs
        case doesNotStart = "does_not_start"
        case outsideNexus = "outside_nexus"
        // A public link with Build holds back the dev server (group 4, 4e).
        case pausedForLink = "paused_for_link"
    }

    public let command: String
    public let port: Int?
    public let state: State
    public let log: String

    public init(command: String, port: Int?, state: State, log: String) {
        self.command = command
        self.port = port
        self.state = state
        self.log = log
    }

    public var text: String {
        switch state {
        case .waitsForPage: "\(command) starts with the first page."
        case .runs: "\(command) runs\(port.map { " on port \($0)" } ?? "")."
        case .doesNotStart: "\(command) does not start. Its log is \(log)."
        case .outsideNexus: "A dev server outside Nexus runs on port \(port.map(String.init) ?? "?"). Nexus starts no second one."
        case .pausedForLink: "\(command) does not run while a public link of this site uses Build."
        }
    }
}

// A newer nexusd can send a state of a dev server, a run state of a workspace or a number of minutes
// that this app does not know (owner, 2026-11-15). The decoders that Swift writes for SiteList,
// SiteInfo and WorkspaceInfo call these functions. So such a value gives nil, and the rest of the
// list still decodes. The same is true for a state or an option of a public link (group 4).
extension KeyedDecodingContainer {
    func decodeIfPresent(_ type: DevServerInfo.Type, forKey key: Key) throws -> DevServerInfo? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: DevServerStop.Type, forKey key: Key) throws -> DevServerStop? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: WorkspaceRunState.Type, forKey key: Key) throws -> WorkspaceRunState? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: WorkspaceIdleTime.Type, forKey key: Key) throws -> WorkspaceIdleTime? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: MergedWorkspaceRemoval.Type, forKey key: Key) throws -> MergedWorkspaceRemoval? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: ShareInfo.Type, forKey key: Key) throws -> ShareInfo? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: ShareOptions.Type, forKey key: Key) throws -> ShareOptions? {
        try? decode(type, forKey: key)
    }

    func decodeIfPresent(_ type: OwnDomainInfo.Type, forKey key: Key) throws -> OwnDomainInfo? {
        try? decode(type, forKey: key)
    }
}

// The change of the links in the posts of a WordPress workspace that did not end yet (Phase 4, 3e).
// progress goes from 0 to 1.
public struct WorkspaceLinkInfo: Codable, Sendable, Hashable {
    public let from: [String]
    public let to: String
    public let progress: Double

    public init(from: [String], to: String, progress: Double) {
        self.from = from
        self.to = to
        self.progress = progress
    }
}

// The load of the dump file into a new workspace. total is nil when a compressed file does not tell
// its size.
public struct WorkspaceDumpProgress: Codable, Sendable, Hashable {
    public let completed: Int64
    public let total: Int64?

    public init(completed: Int64, total: Int64?) {
        self.completed = completed
        self.total = total
    }

    public var fraction: Double? {
        total.map { $0 > 0 ? min(1, Double(completed) / Double($0)) : 0 }
    }
}

// A workspace as the app and nexus workspace list show it. url is nil for a workspace that does
// not run. The problem then says why. A nexusd of part 8b sends only name, worktree, folder and
// branch. An app of part 8b cannot read the sites without worktree, so nexusd always sends it.
// locked is the lock reason of git, empty for a lock without a reason. lastActivity is the newest
// activity of the workspace (owner, 2026-11-15). A nexusd from before item 3b of group 3 sends none.
public struct WorkspaceInfo: Codable, Sendable, Hashable, Identifiable {
    public let name: String
    public let worktree: String
    public let folder: String
    public let branch: String?
    public let hosts: [String]?
    public let url: String?
    public let problem: String?
    public let state: WorkspaceState?
    public let warnings: [String]?
    public let databases: [WorkspaceDatabaseInfo]?
    public let redisIndexes: [String: Int]?
    public let ports: [String: Int]?
    public let app: AppProcessInfo?
    public let links: WorkspaceLinkInfo?
    public let dump: WorkspaceDumpProgress?
    public let documentRoot: String?
    public let locked: String?
    public let lastActivity: Date?
    // The dev server of a Laravel workspace (owner, 2026-11-15).
    public let devServer: DevServerInfo?
    // The run state and "Stop when idle" (owner, 2026-11-15). keepAwake true is "Stop when idle" off.
    // stoppedAfter is the setting "Stop after" at an idle stop. It is nil after a stop on request and
    // while the workspace runs. A nexusd from before the idle stop sends none of these.
    public let runState: WorkspaceRunState?
    public let keepAwake: Bool?
    public let stoppedAfter: WorkspaceIdleTime?
    // share is the public link of the workspace (group 4). A nexusd from before 4b sends none.
    public let share: ShareInfo?

    public var id: String { name }

    public init(
        name: String,
        worktree: String,
        folder: String,
        branch: String? = nil,
        hosts: [String]? = nil,
        url: String? = nil,
        problem: String? = nil,
        state: WorkspaceState? = nil,
        warnings: [String]? = nil,
        databases: [WorkspaceDatabaseInfo]? = nil,
        redisIndexes: [String: Int]? = nil,
        ports: [String: Int]? = nil,
        app: AppProcessInfo? = nil,
        links: WorkspaceLinkInfo? = nil,
        dump: WorkspaceDumpProgress? = nil,
        documentRoot: String? = nil,
        locked: String? = nil,
        lastActivity: Date? = nil,
        devServer: DevServerInfo? = nil,
        runState: WorkspaceRunState? = nil,
        keepAwake: Bool? = nil,
        stoppedAfter: WorkspaceIdleTime? = nil,
        share: ShareInfo? = nil
    ) {
        self.share = share
        self.runState = runState
        self.keepAwake = keepAwake
        self.stoppedAfter = stoppedAfter
        self.devServer = devServer
        self.dump = dump
        self.documentRoot = documentRoot
        self.locked = locked
        self.lastActivity = lastActivity
        self.name = name
        self.worktree = worktree
        self.folder = folder
        self.branch = branch
        self.hosts = hosts
        self.url = url
        self.problem = problem
        self.state = state
        self.warnings = warnings
        self.databases = databases
        self.redisIndexes = redisIndexes
        self.ports = ports
        self.app = app
        self.links = links
    }

    public var isolationProblem: String? {
        if case .notIsolated(let reason) = state {
            return reason
        }

        return nil
    }

    // A nexusd from before the idle stop sends no run state. Its workspaces run.
    public var resolvedRunState: WorkspaceRunState {
        runState ?? .running
    }

    // Stopped and Starting show in place of each state except Preparing (owner, 2026-11-15). nil is
    // Preparing, and running shows the state of the setup.
    public var shownRunState: WorkspaceRunState? {
        guard state != .preparing, state != nil else {
            return nil
        }

        return resolvedRunState
    }

    // The words of the Site screen and of nexus workspace list. A dump that did not load says so in
    // its first sentence (owner, 2026-11-09).
    public var stateText: String {
        switch shownRunState {
        case .stopped?: return "Stopped"
        case .starting?: return "Starting"
        case .running?, nil: break
        }

        return switch state {
        case .notIsolated(let reason) where reason.hasPrefix(WorkspaceDumpText.failed):
            "The dump did not load"
        case .notIsolated(let reason) where reason.hasPrefix(WorkspaceDumpText.gone):
            "The dump file is gone"
        case let state?:
            state.title
        case nil:
            WorkspaceState.preparing.title
        }
    }

    // keepAwake true is "Stop when idle" off. A nexusd from before the idle stop sends no keepAwake.
    public var stopsWhenIdle: Bool {
        keepAwake != true
    }

    public var hasDumpProblem: Bool {
        isolationProblem.map(Self.isDumpProblem) ?? false
    }

    public var isolationMessage: String? {
        isolationProblem.map { Self.isolationMessage(name: name, problem: $0) }
    }

    static func isDumpProblem(_ problem: String) -> Bool {
        problem.hasPrefix(WorkspaceDumpText.failed) || problem.hasPrefix(WorkspaceDumpText.gone)
    }

    // nexusd makes the same text for a command that runs in the workspace (issue #23).
    public static func isolationMessage(name: String, problem: String) -> String {
        let reason = problem.trimmingCharacters(in: .whitespacesAndNewlines)

        // A dump that did not load is no problem of the isolation. Its reason says what happened.
        if isDumpProblem(problem) {
            return "\(name): \(reason)"
        }

        let startsWithArticle = reason.hasPrefix("The ") || reason.hasPrefix("A ")
        let cause = startsWithArticle ? reason.firstLetterLowercased : reason
        let sentence = cause.hasSuffix(".") ? cause : "\(cause)."

        return "\(name) is not isolated: \(sentence) Nexus starts no background process for it."
    }
}

// The answer of removeWorkspaces. removed holds each name that has no workspace now, also a name
// that had no workspace before the request. kept holds each workspace that git did not remove,
// with the reason. warnings holds the commands before removal that failed, each with the name of
// its workspace in front.
public struct WorkspaceRemovals: Codable, Sendable, Equatable {
    public let removed: [String]
    public let kept: [KeptWorkspace]
    public let warnings: [String]

    public init(removed: [String], kept: [KeptWorkspace], warnings: [String]) {
        self.removed = removed
        self.kept = kept
        self.warnings = warnings
    }
}

public struct KeptWorkspace: Codable, Sendable, Equatable {
    public let name: String
    public let reason: String

    public init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }
}

// What nexus php, composer, node or npm runs (D38). The arguments come before the arguments of
// the user. The environment replaces these keys. The folders of path go first on the PATH. So a
// program that the tool starts gets the same version. An example is php in a Composer script.
public struct ToolCommand: Codable, Sendable, Equatable {
    public let executable: String
    public let arguments: [String]
    public var environment: [String: String]
    public var path: [String]
    // The core folder of WordPress for nexus wp. The nexus command adds it as --path, because only
    // the nexus command sees the arguments of the user (Phase 4, 3c).
    public var wordPressCore: String?
    // The folder with pcov.enabled = 1 (owner, 2026-11-09). The nexus command adds it to
    // PHP_INI_SCAN_DIR for a command with --coverage.
    public var coverageFolder: String?
    // The folder with the prepend file of the dump viewer. nexusd gives it only to php of the user
    // and to the background processes while the setting "Commands and queue workers" is on. A test
    // run sends no dump, because the prepend file finds the test run itself.
    public var dumpsFolder: String?
    // The folder that loads Xdebug, for nexus debug only (owner, 2026-11-14). nil from an older
    // nexusd.
    public var xdebugFolder: String?
    // The reason why a stopped workspace did not start for this command (owner, 2026-11-15). The
    // nexus command prints it on the error output, and then the program runs. It also holds the
    // reason why the workspace is not isolated (issue #23). So an older nexus command prints that too.
    public var startProblem: String?
    // The arguments of a database client name a server that is not of Nexus. A link then runs the
    // next program on the PATH, and this command only when there is none (decision 24 of group 12).
    public var nextProgramFirst: Bool?

    public static let xdebugSession = "nexus"

    public init(executable: String, arguments: [String] = [], environment: [String: String] = [:], path: [String] = [], wordPressCore: String? = nil, coverageFolder: String? = nil, dumpsFolder: String? = nil, xdebugFolder: String? = nil, startProblem: String? = nil, nextProgramFirst: Bool? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.path = path
        self.wordPressCore = wordPressCore
        self.coverageFolder = coverageFolder
        self.dumpsFolder = dumpsFolder
        self.xdebugFolder = xdebugFolder
        self.startProblem = startProblem
        self.nextProgramFirst = nextProgramFirst
    }

    // phpunit, pest, paratest and php artisan test name each coverage report with --coverage. The
    // test impact analysis of Pest (--tia) and its mutation tests (--mutate) need a coverage
    // driver too. Without one, --tia runs every test and says nothing.
    public static func asksForCoverage(_ arguments: [String]) -> Bool {
        arguments.contains { argument in
            ["--coverage", "--tia", "--mutate"].contains { argument.hasPrefix($0) }
        }
    }

    // A PHP that the command starts gets the folders too, because they are in the environment. An
    // example is the PHP of php artisan test. A PHP that starts through the nexus command again
    // keeps the coverage folder of the run that started it. An example is a worker of paratest
    // in a Composer script, because Composer gives it the php link of Nexus as PHP_BINARY.
    public func environment(for arguments: [String], inherited: [String: String] = [:]) -> [String: String] {
        var folders: [String] = []
        var changed = environment
        let inheritsCoverage = coverageFolder.map { folder in
            (inherited["PHP_INI_SCAN_DIR"] ?? "").split(separator: ":").contains { String($0) == folder }
        } ?? false

        // The trigger is in the environment. So each PHP that the command starts also starts a
        // debug session. Composer starts again without Xdebug unless COMPOSER_ALLOW_XDEBUG is set.
        if let xdebugFolder {
            folders.append(xdebugFolder)
            changed["XDEBUG_SESSION"] = Self.xdebugSession
            changed["COMPOSER_ALLOW_XDEBUG"] = "1"
        }

        if let coverageFolder, Self.asksForCoverage(arguments) || inheritsCoverage {
            folders.append(coverageFolder)
        }

        if let dumpsFolder {
            folders.append(dumpsFolder)
        }

        guard !folders.isEmpty else {
            return changed
        }

        changed["PHP_INI_SCAN_DIR"] = ([changed["PHP_INI_SCAN_DIR"]].compactMap { $0 } + folders).joined(separator: ":")
        return changed
    }
}

// The sites in the order of the sidebar. The layout holds every group and every site outside a
// group and outside a parked folder.
public struct SiteList: Codable, Sendable, Equatable {
    public let sites: [SiteInfo]
    public let layout: [SiteLayoutEntry]
    public let parkedFolders: [String]
    public let defaults: SiteDefaults
    public let tld: String
    // What a new workspace of a site on Default gets. nexusd from before this choice sends none.
    public let newWorkspaceDatabases: WorkspaceDatabaseKind?
    // "Old after" of Settings > Workspaces. The Site screen counts the old workspaces with it. A
    // nexusd from before item 3b of group 3 sends none.
    public let oldAfterDays: Int?
    // Settings > Sites, Stop a dev server after (owner, 2026-11-15). A nexusd from before this
    // setting sends none. An unknown number of minutes also gives nil.
    public let devServerStop: DevServerStop?
    // The setting "Stop after", for the footer of the Site screen (owner, 2026-11-15). A nexusd from
    // before this setting sends none.
    public let stopIdleAfter: WorkspaceIdleTime?
    // Settings > Sharing and the own domain (group 4). ownDomain is nil without a domain. A nexusd
    // from before 4b sends neither of them.
    public let shareDefaults: ShareOptions?
    public let ownDomain: OwnDomainInfo?

    public init(sites: [SiteInfo], layout: [SiteLayoutEntry], parkedFolders: [String], defaults: SiteDefaults, tld: String, newWorkspaceDatabases: WorkspaceDatabaseKind? = nil, oldAfterDays: Int? = nil, devServerStop: DevServerStop? = nil, stopIdleAfter: WorkspaceIdleTime? = nil, shareDefaults: ShareOptions? = nil, ownDomain: OwnDomainInfo? = nil) {
        self.sites = sites
        self.layout = layout
        self.parkedFolders = parkedFolders
        self.defaults = defaults
        self.tld = tld
        self.newWorkspaceDatabases = newWorkspaceDatabases
        self.oldAfterDays = oldAfterDays
        self.devServerStop = devServerStop
        self.stopIdleAfter = stopIdleAfter
        self.shareDefaults = shareDefaults
        self.ownDomain = ownDomain
    }
}

// An extension or a module with a switch. The help says what it does. A switch that is not
// available is locked, because the package does not have that extension yet.
public struct Toggle: Codable, Sendable, Equatable {
    public let name: String
    public let enabled: Bool
    public let required: Bool
    public let help: String?
    public let available: Bool

    public init(name: String, enabled: Bool, required: Bool, help: String? = nil, available: Bool = true) {
        self.name = name
        self.enabled = enabled
        self.required = required
        self.help = help
        self.available = available
    }

    // A nexusd from before 1.1.0 sends no available field.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        required = try container.decode(Bool.self, forKey: .required)
        help = try container.decodeIfPresent(String.self, forKey: .help)
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? true
    }
}

// A custom php.ini line that PHP refused (D60). The line counts from 1. It is nil when PHP
// refused the lines together but not one line alone.
public struct PHPSettingsError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public let php: String
    public let line: Int?
    public let message: String

    public init(php: String, line: Int?, message: String) {
        self.php = php
        self.line = line
        self.message = message
    }

    public var description: String {
        "\(LineErrorText.text(message, line: line)). PHP \(php) keeps its old custom settings."
    }
}

// An error of custom lines starts with its line, for example "Line 3: unknown directive". An
// error without a line starts with its message.
public enum LineErrorText {
    public static func text(_ message: String, line: Int?) -> String {
        line.map { "Line \($0): \(message)" } ?? message
    }
}

// A custom nginx or Apache line of a site that nginx -t or httpd -t refused (owner, 2026-11-14).
// The line counts from 1. It is nil when the error is in a line of Nexus, for example a second
// location /.
public struct SiteLinesError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public let host: String
    public let server: WebServer
    public let line: Int?
    public let message: String

    public init(host: String, server: WebServer, line: Int?, message: String) {
        self.host = host
        self.server = server
        self.line = line
        self.message = message
    }

    public var description: String {
        "\(LineErrorText.text(message, line: line)). \(host) keeps its old \(server.displayName) lines."
    }
}

// A Node line of NodeLines.fromProject gives the site the line of its project again. A command of
// Site.commandFromProject gives the site the script of package.json again.
public struct SiteChange: Codable, Sendable, Equatable {
    public var php: String?
    public var server: WebServer?
    public var aliases: [String]?
    public var node: String?
    public var automaticWorkspaces: Bool?
    public var workspaceKeys: [WorkspaceEnvKey]?
    public var workspaceCommands: [String]?
    public var backgroundCommands: [String]?
    public var workspaceProcesses: Bool?
    public var mainProcesses: Bool?
    public var runsAs: SiteKind?
    public var command: String?
    public var address: String?
    public var workspaceDatabases: WorkspaceDatabaseChoice?
    public var workspaceSeeders: Bool?
    // A folder in the site folder. An empty value gives the automatic document root again.
    public var documentRoot: String?
    public var removalCommands: [String]?
    public var workspaceFiles: [String]?
    // A path. An empty value removes the dump file.
    public var workspaceDump: String?
    // The added live URLs of a WordPress dump. An empty list removes them.
    public var workspaceDumpURLs: [String]?

    public init(
        php: String? = nil,
        server: WebServer? = nil,
        aliases: [String]? = nil,
        node: String? = nil,
        automaticWorkspaces: Bool? = nil,
        workspaceKeys: [WorkspaceEnvKey]? = nil,
        workspaceCommands: [String]? = nil,
        backgroundCommands: [String]? = nil,
        workspaceProcesses: Bool? = nil,
        mainProcesses: Bool? = nil,
        runsAs: SiteKind? = nil,
        command: String? = nil,
        address: String? = nil,
        workspaceDatabases: WorkspaceDatabaseChoice? = nil,
        workspaceSeeders: Bool? = nil,
        documentRoot: String? = nil,
        removalCommands: [String]? = nil,
        workspaceFiles: [String]? = nil,
        workspaceDump: String? = nil,
        workspaceDumpURLs: [String]? = nil
    ) {
        self.workspaceDump = workspaceDump
        self.workspaceDumpURLs = workspaceDumpURLs
        self.documentRoot = documentRoot
        self.removalCommands = removalCommands
        self.workspaceFiles = workspaceFiles
        self.php = php
        self.server = server
        self.aliases = aliases
        self.node = node
        self.automaticWorkspaces = automaticWorkspaces
        self.workspaceKeys = workspaceKeys
        self.workspaceCommands = workspaceCommands
        self.backgroundCommands = backgroundCommands
        self.workspaceProcesses = workspaceProcesses
        self.mainProcesses = mainProcesses
        self.runsAs = runsAs
        self.command = command
        self.address = address
        self.workspaceDatabases = workspaceDatabases
        self.workspaceSeeders = workspaceSeeders
    }
}

public struct DatabaseInstance: Codable, Sendable, Equatable {
    public let id: String
    public let kind: DatabaseKind
    public let version: String
    public let port: Int
    public let account: DatabaseAccount
    public let running: Bool
    public let dataFolder: String

    public init(id: String, kind: DatabaseKind, version: String, port: Int, account: DatabaseAccount, running: Bool, dataFolder: String) {
        self.id = id
        self.kind = kind
        self.version = version
        self.port = port
        self.account = account
        self.running = running
        self.dataFolder = dataFolder
    }

    public func url(database: String? = nil) -> URL? {
        kind.url(port: port, account: account, database: database)
    }
}

extension DatabaseKind {
    // Without a database, a PostgreSQL client opens the database with the name of the user,
    // and initdb makes no database root. So PostgreSQL opens the database postgres. An empty
    // password gives no password in the link. A MongoDB without a password has no user, and a
    // user in the link makes the client log in. So its link then has no user.
    public func url(port: Int, account: DatabaseAccount, database: String? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.user = self == .mongodb && account.password.isEmpty ? nil : account.user
        components.password = account.password.isEmpty ? nil : account.password
        components.host = "127.0.0.1"
        components.port = port
        components.path = (database ?? (self == .postgresql ? "postgres" : nil)).map { "/\($0)" } ?? ""

        // The user of a MongoDB is in the database admin. A client looks for it in the database of
        // the link without this setting.
        if self == .mongodb, !account.password.isEmpty, database != nil {
            components.queryItems = [URLQueryItem(name: "authSource", value: "admin")]
        }

        return components.url
    }
}

// A database that a site or a workspace uses (owner, 2026-11-09, Herd item 19). A database on a
// server of Nexus has its instance, its kind and the account of that server. A workspace uses the
// server of the workspace (D66), so its port is not the port of the instance. connection is the
// Laravel connection. WordPress and a workspace have none.
public struct DatabaseConnectionInfo: Codable, Sendable, Equatable {
    public let connection: String?
    public let database: String
    public let host: String
    public let port: Int?
    public let instance: String?
    public let kind: DatabaseKind?
    public let account: DatabaseAccount?

    public init(connection: String?, database: String, host: String, port: Int?, instance: String?, kind: DatabaseKind?, account: DatabaseAccount?) {
        self.connection = connection
        self.database = database
        self.host = host
        self.port = port
        self.instance = instance
        self.kind = kind
        self.account = account
    }

    public var url: URL? {
        guard let kind, let port, let account else {
            return nil
        }

        return kind.url(port: port, account: account, database: database.isEmpty ? nil : database)
    }
}

// A database server of Nexus: an instance, or the server of a workspace on a clone of an instance
// (D66). site is a host of the site of the workspace.
public enum DatabaseTarget: Codable, Sendable, Equatable {
    case instance(String)
    case workspace(site: String, name: String, instance: String)

    public var instanceID: String {
        switch self {
        case .instance(let id): id
        case .workspace(_, _, let instance): instance
        }
    }

    public var serverName: String {
        switch self {
        case .instance(let id): id
        case .workspace(_, let name, let instance): "the server of the workspace \(name) (\(instance))"
        }
    }
}

// usedBy names the sites whose .env points to this database.
public struct DatabaseSize: Codable, Sendable, Equatable {
    public let name: String
    public let bytes: Int64
    public let usedBy: [String]?

    public init(name: String, bytes: Int64, usedBy: [String]? = nil) {
        self.name = name
        self.bytes = bytes
        self.usedBy = usedBy
    }
}

// A start that failed because another program listens on the port of the service (D31). The
// owner is nil when the program belongs to another user, because lsof cannot see it then. A
// service with more ports, such as nginx or the mail service, names the port with portKey. An
// older nexusd sends no portKey.
public struct PortConflict: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public let service: String
    public let port: Int
    public let owner: PortOwner?
    public let suggestedPort: Int
    public let portKey: String?

    public init(service: String, port: Int, owner: PortOwner?, suggestedPort: Int, portKey: String? = nil) {
        self.service = service
        self.port = port
        self.owner = owner
        self.suggestedPort = suggestedPort
        self.portKey = portKey
    }

    public var description: String {
        let holder = owner.map { "\($0.description)" } ?? "a process that Nexus cannot see, probably one of another user"
        return "Port \(port) is in use by \(holder). Stop that app, or give \(service) another port, for example: nexus port \(portKey ?? service) \(suggestedPort)"
    }

    // The app reads the number again before a stop. Another program can have it by then.
    public static func otherProgramText(port: Int, service: String) -> String {
        "Another program uses port \(port) now. Nexus stopped nothing. Start \(service) again. Nexus then shows the program that uses the port."
    }
}

// The apps that open a database (D36), in the order that Nexus tries them.
public enum DatabaseApp: String, Codable, Sendable, CaseIterable {
    case tablePlus = "table_plus"
    case sequelAce = "sequel_ace"
    case compass = "mongodb_compass"

    public var name: String {
        switch self {
        case .tablePlus: "TablePlus"
        case .sequelAce: "Sequel Ace"
        case .compass: "MongoDB Compass"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .tablePlus: "com.tinyapp.TablePlus"
        case .sequelAce: "com.sequel-ace.sequel-ace"
        case .compass: "com.mongodb.compass"
        }
    }

    public func opens(_ kind: DatabaseKind) -> Bool {
        switch self {
        case .tablePlus: true
        case .sequelAce: kind.usesMySQLProtocol
        case .compass: kind == .mongodb
        }
    }
}

// The server that a copy reads from. A port of nil means the standard port of the instance
// that receives the copy, for example 3306 for MySQL.
public struct DatabaseServer: Codable, Sendable, Equatable {
    public var host: String
    public var port: Int?
    public var account: DatabaseAccount
    // A socket file wins over the host and the port. Only MySQL and MariaDB read it. PostgreSQL
    // has the folder of its socket in host.
    public var socket: String?
    // Only MongoDB reads a URL, for example mongodb+srv:// of MongoDB Atlas. It wins over the host,
    // the port and the user. The password of the account goes with it when the URL has none.
    public var url: String?

    public init(host: String = "127.0.0.1", port: Int? = nil, account: DatabaseAccount = .standard, socket: String? = nil, url: String? = nil) {
        self.host = host
        self.port = port
        self.account = account
        self.socket = socket
        self.url = url
    }
}

// What happens to a database that exists already when a dump goes into it. Without a choice the
// import stops, and nothing changes. Before each choice, Nexus puts a copy of the database in the
// trash (owner, 2026-11-09).
public enum DumpExisting: String, Codable, Sendable, CaseIterable {
    case replaceTables = "replace_tables"
    case replaceDatabase = "replace_database"
}

// Loads a dump file into a database (owner, 2026-11-09). file is a path. dump names the file in a
// .zip or .tar archive. name is the database on the server of the target.
public struct DumpImport: Codable, Sendable, Equatable {
    public var file: String
    public var dump: String?
    public var target: DatabaseTarget
    public var name: String
    public var existing: DumpExisting?

    public init(file: String, dump: String? = nil, target: DatabaseTarget, name: String, existing: DumpExisting? = nil) {
        self.file = file
        self.dump = dump
        self.target = target
        self.name = name
        self.existing = existing
    }
}

// What the sheet "Import a database" asks before an import of a dump file. With a target and a
// name, nexusd also reads the tables of that database when it exists.
public struct DumpInspection: Codable, Sendable, Equatable {
    public var file: String
    public var dump: String?
    public var target: DatabaseTarget?
    public var name: String?

    public init(file: String, dump: String? = nil, target: DatabaseTarget? = nil, name: String? = nil) {
        self.file = file
        self.dump = dump
        self.target = target
        self.name = name
    }
}

// dumps lists the dumps of an archive. dump is the one that the import uses, nil when the archive
// has more than one and the user did not choose. tables are the tables of the dump. existingTables
// is nil when the database does not exist. problem says why the import cannot start.
public struct DumpInfo: Codable, Sendable, Equatable {
    public var dumps: [String]
    public var dump: String?
    public var format: DumpFormat?
    public var bytes: Int64
    public var tables: [String]?
    public var existingTables: [String]?
    public var problem: String?

    public init(dumps: [String] = [], dump: String? = nil, format: DumpFormat? = nil, bytes: Int64 = 0, tables: [String]? = nil, existingTables: [String]? = nil, problem: String? = nil) {
        self.dumps = dumps
        self.dump = dump
        self.format = format
        self.bytes = bytes
        self.tables = tables
        self.existingTables = existingTables
        self.problem = problem
    }
}

// Copies a database from another server into an instance of Nexus (D37). The other server is
// only read.
public struct DatabaseCopy: Codable, Sendable, Equatable {
    public var source: DatabaseServer
    public var database: String
    public var instance: String
    public var name: String?
    public var replace: Bool

    public init(source: DatabaseServer, database: String, instance: String, name: String? = nil, replace: Bool = false) {
        self.source = source
        self.database = database
        self.instance = instance
        self.name = name
        self.replace = replace
    }
}

// One service as the app shows it. The name is the package, for example nginx, httpd, php or
// mysql. DNS has the name dns and no line or version. A problem does not change the state: a DNS
// server that macOS does not use yet still runs and holds its port. Only a database instance has
// an account. Only a service with its own data has a data folder. The toggles are the extensions
// of PHP and the modules of nginx and Apache. Only PHP has custom settings. usedBy names the
// sites of a PHP version. The note explains how the service works.
public struct ServiceInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let line: String
    public let version: String
    public let ports: [Int]
    public let state: ServiceState
    public let problem: String?
    public let portConflict: PortConflict?
    public let logFile: String?
    public let dataFolder: String?
    public let account: DatabaseAccount?
    public let toggles: [Toggle]?
    public let customSettings: [String]?
    public let usedBy: [String]?
    public let note: String?

    public init(
        id: String,
        name: String,
        line: String,
        version: String,
        ports: [Int],
        state: ServiceState,
        problem: String? = nil,
        portConflict: PortConflict? = nil,
        logFile: String? = nil,
        dataFolder: String? = nil,
        account: DatabaseAccount? = nil,
        toggles: [Toggle]? = nil,
        customSettings: [String]? = nil,
        usedBy: [String]? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.name = name
        self.line = line
        self.version = version
        self.ports = ports
        self.state = state
        self.problem = problem
        self.portConflict = portConflict
        self.logFile = logFile
        self.dataFolder = dataFolder
        self.account = account
        self.toggles = toggles
        self.customSettings = customSettings
        self.usedBy = usedBy
        self.note = note
    }
}

public struct ServiceList: Codable, Sendable, Equatable {
    public let services: [ServiceInfo]
    // The services that "Start stopped services" starts (D63).
    public let stoppedByStopAll: [String]
    // Whether other devices on the network can open the sites. nginx applies it.
    public let lanAccess: Bool?
    // The account that a new database instance gets at its first start (D35).
    public let newInstanceAccount: DatabaseAccount?
    // The build of the running nexusd. An older nexusd does not send it.
    public let build: String?
    // The new build of the app on disk, which nexusd starts by itself after its work. When it is
    // the build of the app, the app does not restart nexusd. A nexusd of 0.1.1 and older does not
    // send it.
    public let updateBuild: String?
    // The name, line and version of each installed package. Node, Composer and WP-CLI have no
    // service. So without this list the app did not see a remove of them from the command line.
    // An older nexusd does not send it.
    public let installed: [String]?
    // The ports of Nexus that Herd also listens on while it runs, for example 80, 443 and 3306.
    // Herd listens on 127.0.0.1, so macOS gives it the connections to these ports and not Nexus.
    // An older nexusd does not send it.
    public let herdPorts: [Int]?

    public init(services: [ServiceInfo], stoppedByStopAll: [String], lanAccess: Bool? = nil, newInstanceAccount: DatabaseAccount? = nil, build: String? = nil, updateBuild: String? = nil, installed: [String]? = nil, herdPorts: [Int]? = nil) {
        self.services = services
        self.stoppedByStopAll = stoppedByStopAll
        self.lanAccess = lanAccess
        self.newInstanceAccount = newInstanceAccount
        self.build = build
        self.updateBuild = updateBuild
        self.installed = installed
        self.herdPorts = herdPorts
    }
}

// The root CA of Nexus. validUntil is nil when Nexus has no root CA yet. Nexus makes it for the
// first site or at the first trust.
public struct RootCertificateInfo: Codable, Sendable, Equatable {
    public let trusted: Bool
    public let validUntil: Date?
    public let file: String

    public init(trusted: Bool, validUntil: Date?, file: String) {
        self.trusted = trusted
        self.validUntil = validUntil
        self.file = file
    }
}

// The work of a task that runs in nexusd. An update is a download of a newer build of a version
// line that is installed already.
public enum TaskWork: Codable, Sendable, Equatable {
    case install(name: String, line: String, version: String, update: Bool)
    case copyDatabase(database: String, instance: String, name: String)
    // workspace names the removed workspace of the dump (owner, 2026-11-15). An older
    // nexusd sends no workspace.
    case dumpDatabase(name: String, instance: String, workspace: String? = nil)
    case importDump(file: String, instance: String, name: String)
    // A large database shows this work also after the command that asked for it goes on.
    case saveRestorePoint(id: String, name: String, target: RestorePointTarget)
    case goBack(id: String, name: String, target: RestorePointTarget)
    case exportDatabase(name: String, target: RestorePointTarget?, file: String)
    case createSite(name: String, template: SiteTemplate)
    case importSite(name: String)
    case moveFromHerd
}

public enum TaskStepState: String, Codable, Sendable {
    case waiting
    case running
    case done
    case failed
}

// One step of a task with steps, such as a new site (3i). detail is the label of the spinner of
// the tool that runs now. seconds is the time of a step that ended.
public struct TaskStep: Codable, Sendable, Equatable {
    public var title: String
    public var state: TaskStepState
    public var detail: String?
    public var seconds: Int?

    public init(title: String, state: TaskStepState = .waiting, detail: String? = nil, seconds: Int? = nil) {
        self.title = title
        self.state = state
        self.detail = detail
        self.seconds = seconds
    }
}

// One file in the Nexus trash (D53).
public struct DatabaseDump: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let path: String
    public let bytes: Int64
    public let date: Date

    public var id: String { path }

    public init(name: String, path: String, bytes: Int64, date: Date) {
        self.name = name
        self.path = path
        self.bytes = bytes
        self.date = date
    }
}

// A task that runs for a long time and can stop (part 6f). completed and total count bytes. The
// total of a database copy is an estimate from the size of the tables on the other server, so
// completed can pass it. A database copy of MySQL or MariaDB names the table that it copies.
// PostgreSQL gives no table names in its dump.
public struct TaskInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let work: TaskWork
    public let started: Date
    public let completed: Int64
    public let total: Int64?
    public let table: String?
    public let tableNumber: Int?
    public let tableCount: Int?
    public let steps: [TaskStep]?
    public let log: [String]?
    public let logFile: String?

    public init(id: String, work: TaskWork, started: Date, completed: Int64 = 0, total: Int64? = nil, table: String? = nil, tableNumber: Int? = nil, tableCount: Int? = nil, steps: [TaskStep]? = nil, log: [String]? = nil, logFile: String? = nil) {
        self.id = id
        self.work = work
        self.started = started
        self.completed = completed
        self.total = total
        self.table = table
        self.tableNumber = tableNumber
        self.tableCount = tableCount
        self.steps = steps
        self.log = log
        self.logFile = logFile
    }
}

// The answer to a new site. The password of the admin user of WordPress comes only here. Nexus
// does not store it (3l).
public struct CreatedSite: Codable, Sendable, Equatable {
    public let host: String
    public let url: String
    public let folder: String
    public let message: String
    public let adminUser: String?
    public let adminPassword: String?
    // The names of the backup plugins that Nexus turned off in a site from a backup.
    public let pluginsOff: [String]?

    public init(host: String, url: String, folder: String, message: String, adminUser: String? = nil, adminPassword: String? = nil, pluginsOff: [String]? = nil) {
        self.host = host
        self.url = url
        self.folder = folder
        self.message = message
        self.adminUser = adminUser
        self.adminPassword = adminPassword
        self.pluginsOff = pluginsOff
    }
}

// A new site that failed keeps its folder, its database and its log, so the user can look at
// them. id names them for "Move to trash".
public struct SiteCreationFailure: Codable, Sendable, Equatable {
    public let id: String
    public let message: String
    public let steps: [TaskStep]
    public let log: [String]
    public let logFile: String
    public let folder: String
    public let database: String?
    // The host of a site that is in Nexus already. "Move to trash" removes it too.
    public let site: String?

    public init(id: String, message: String, steps: [TaskStep], log: [String], logFile: String, folder: String, database: String?, site: String? = nil) {
        self.id = id
        self.message = message
        self.steps = steps
        self.log = log
        self.logFile = logFile
        self.folder = folder
        self.database = database
        self.site = site
    }
}

public struct TaskList: Codable, Sendable, Equatable {
    public let tasks: [TaskInfo]

    public init(tasks: [TaskInfo]) {
        self.tasks = tasks
    }
}

// What nexusd sends to the app without a request, after each change. A new watcher gets dumpList
// with all requests. After that dumpChanges brings only the changed request headers. dumpList comes
// again after a change of the settings, the blocks, the receiver or the problem.
public enum NexusEvent: Codable, Sendable, Equatable {
    case services(ServiceList)
    case sites(SiteList)
    case tasks(TaskList)
    case dumpList(DumpList)
    case dumpChanges(DumpChange)
    case restorePoints(RestorePointList)
}

public enum NexusRequest: Codable, Sendable, Equatable {
    case status
    case start(service: String)
    case stop(service: String)
    case restart(service: String)
    case stopAll
    case startStopped
    case setPort(service: String, port: Int)
    case setWebPorts(http: Int, https: Int)
    case available
    case installed
    case install(name: String, line: String)
    case remove(name: String, line: String)
    case trust
    case rootCertificate
    case certificate(hosts: [String])
    case hosts
    case addHost(String)
    case removeHost(String)
    case uninstall
    // The switch "Send crash reports to Nexus" of Settings > Advanced. nexusd reads the setting at
    // its start, and this request applies a change at once.
    case crashReports(enabled: Bool)
    case sites
    case addSite(folder: String, host: String?, aliases: [String], php: String?, server: WebServer?, group: String? = nil, runsAs: SiteKind? = nil, command: String? = nil, address: String? = nil, node: String? = nil, workspaceDatabases: WorkspaceDatabaseKind? = nil)
    // A new site from a template (3i). The answer is siteCreated or siteNotCreated.
    case createSite(NewSite)
    // Moves the folder of a new site that failed to the Trash and drops its database. Only what
    // that task made goes.
    case removeSiteLeftovers(id: String)
    // A backup of WordPress (3f). The answer to inspect is backup, and an import answers as
    // createSite does. nexusd checks the password of UpdraftPlus and Duplicator, because the prefix and
    // the URL of the site are encrypted too.
    case inspectBackup(path: String, password: String? = nil)
    case importSite(SiteImport)
    case removeSite(host: String)
    case editSite(host: String, change: SiteChange)
    // Starts the Node.js app of the main checkout again, or of the workspace with this name (D67).
    case restartApp(host: String, workspace: String?)
    case park(folder: String, php: String?, server: WebServer?)
    case unpark(folder: String)
    case setSiteLayout([SiteLayoutEntry])
    case siteDefaults
    case setSiteDefaults(SiteDefaults)
    // Settings > Sites, Stop a dev server after (owner, 2026-11-15).
    case setDevServerStop(DevServerStop)
    case extensions(php: String)
    case setExtension(php: String, name: String, enabled: Bool)
    case modules(server: WebServer)
    case setModule(server: WebServer, name: String, enabled: Bool)
    case customSettings(php: String)
    case setCustomSettings(php: String, lines: [String])
    // The custom nginx or Apache lines of a PHP site (owner, 2026-11-14). The answer to siteLines is
    // lines. The answer to setSiteLines is done or invalidSiteLines.
    case siteLines(host: String)
    case setSiteLines(host: String, lines: [String])
    case lan(enabled: Bool?)
    // nil shows the dev TLD. Another value changes it.
    case tld(String?)
    case databases
    case databaseSizes(instance: String)
    case setAccount(instance: String, account: DatabaseAccount)
    case setNewInstanceAccount(DatabaseAccount)
    case copyDatabase(DatabaseCopy)
    // The databases on another server, read with the client of the instance.
    case sourceDatabases(source: DatabaseServer, instance: String)
    case stopTask(id: String)
    // The command that a tool runs in this folder, with the versions of its site (D38). The
    // arguments can name the folder of another site, for example php /Sites/shop/artisan. That
    // site wins then. An older nexus command sends no argumentFolder. debug is true for nexus
    // debug. nexusd then gives xdebugFolder, or refuses a PHP version without Xdebug. activity is
    // false for a link in a background process of Nexus and for php -m of the MCP server. That
    // request is no activity and starts no workspace. An older nexus command sends no activity, so
    // its request counts (owner, 2026-11-15). server is the port or the socket that the arguments
    // of a database client name (decision 24 of group 12).
    case tool(ProjectTool, folder: String, argumentFolder: String? = nil, debug: Bool? = nil, activity: Bool? = nil, server: ToolServer? = nil)
    // The configuration of the Laravel application that holds this folder (D43). php is a version
    // line. Without it the PHP of the site applies.
    case probe(folder: String, php: String?)
    // What the .env of each workspace of this site gets, with {workspace} in the values.
    case workspaceEnv(host: String)
    // The database connections of a Laravel site, for its Site screen.
    case siteDatabases(host: String)
    // The databases of a site or of one of its workspaces, with the account of the server, for
    // nexus db connection.
    case databaseConnections(host: String, workspace: String?)
    // The databases on a server of Nexus, and a new empty database there. No request drops a
    // database, so an agent cannot remove one by mistake.
    case serverDatabases(DatabaseTarget)
    case createDatabase(DatabaseTarget, name: String)
    // The configuration and the database of a WordPress site (Phase 4, 3b), and the three actions of
    // its Site screen.
    case wordPressSite(host: String)
    // The values that the user confirmed. nexusd refuses when they are not true any more.
    case setUpWordPress(host: String, database: String, instance: String)
    case createWordPressDatabase(host: String)
    // A user also sets DB_USER and DB_PASSWORD to the account of the instance.
    case setWordPressDBHost(host: String, value: String, user: String?)
    // The site URL and HTTPS (Phase 4, 3d). The plan is what the user confirmed.
    case changeWordPressURLs(host: String, plan: WordPressURLPlan)
    case undoWordPressURLChange(host: String, plan: WordPressURLPlan)
    // The server, the account and the database of wp-config.php, for "Copy to Nexus…". The
    // password is in it, so the Site screen asks for it only after the click.
    case wordPressCopySource(host: String)
    // The plugins that the user confirmed (Phase 4, 3h).
    case turnOffMailPlugins(host: String, folders: [String])
    // The lines for workspaces in a tracked wp-config.php that the user confirmed (Phase 4, 3e).
    case addWordPressWorkspaceLines(host: String, lines: WordPressWorkspaceLines)
    // The background processes of a site that the user did not change (D52).
    case backgroundPreset(host: String)
    // newCommands also runs each command of the site that did not end well in this workspace yet,
    // for example a command that the site got after the setup (decision 9 of group 12).
    case retryWorkspace(host: String, name: String, newCommands: Bool? = nil)
    // Makes a workspace for the worktree that holds this folder (D40).
    case createWorkspace(folder: String, databases: WorkspaceDatabaseKind? = nil)
    // Makes a git worktree for a branch of the site that holds this folder, and its workspace.
    case createWorktree(folder: String, branch: String, databases: WorkspaceDatabaseKind? = nil)
    // Removes the worktree with git. The workspace then goes as for each removal (D53).
    case removeWorkspace(host: String, name: String, force: Bool)
    // The removal of the app (group 3, 3a and 3b). git removes each worktree without --force. The
    // answer comes when the records are gone, before the dumps. host is a host of a site of the
    // project.
    case removeWorkspaces(host: String, names: [String])
    // Stops or starts a workspace, or sets "Stop when idle". keepAwake true turns "Stop when idle"
    // off. nil keeps the switch. A stop and a start without keepAwake keep the switch (owner,
    // 2026-11-15).
    case stopWorkspace(host: String, name: String)
    case startWorkspace(host: String, name: String, keepAwake: Bool? = nil)
    case setKeepAwake(host: String, name: String, keepAwake: Bool)
    case workspaceSettings
    case setWorkspaceSettings(WorkspaceSettings)
    // The old workspaces of a site with the signs of git (owner, 2026-11-15). days nil uses "Old
    // after" of Settings > Workspaces.
    case oldWorkspaces(host: String, days: Int? = nil)
    // The notifications about old workspaces that are due now. nexusd notes each one as sent.
    case oldWorkspaceNotices
    // What the rule for merged workspaces says about each workspace of a site (owner, 2026-12-18,
    // issue #23). Without a host it is each site. after is a choice of "Remove" in Settings >
    // Workspaces. nil does not wait for a time without activity.
    case mergedWorkspaces(host: String? = nil, after: MergedWorkspaceRemoval? = nil)
    // Removes each workspace that the rule lets go, without a wait for a time without activity. The
    // answer comes when the records are gone, before the dumps.
    case removeMergedWorkspaces(host: String? = nil)
    // The workspaces that nexusd removed by itself since the last question.
    case mergedWorkspaceNotices
    case dumps
    case emptyTrash
    // file is a path, or a name in the Nexus trash.
    case restoreDump(file: String, instance: String, name: String)
    case importDump(DumpImport)
    case inspectDump(DumpInspection)
    // nil gives the restore points of each database.
    case restorePoints(RestorePointTarget?)
    // The databases of a site or of one of its workspaces that can have restore points. The default
    // connection comes first.
    case restorePointTargets(host: String, workspace: String?)
    case saveRestorePoint(RestorePointTarget, name: String?, site: String? = nil)
    case goBackToRestorePoint(id: String)
    // stays: only the user removes it.
    case keepRestorePoint(id: String, stays: Bool)
    case removeRestorePoint(id: String)
    case exportDatabase(DatabaseExport)
    case restorePointSettings
    case setRestorePointSettings(RestorePointSettings)
    // The php and wp links ask this before a command that can empty a database. The answer has the
    // database to save, if any. The second request saves it.
    case prepareCommand(CommandCheck)
    case saveBeforeCommand(CommandDatabase, command: String)
    // The mail service (Phase 3): its ports, the outbox and the settings.
    case mailStatus
    case clearOutbox
    case setMailSettings(MailSettings)
    // The user saw the number of mails that the limits removed. The count starts again at 0.
    case acknowledgeRemovedMails
    // Where the main checkout of a site sends its mail, "Send mail to Nexus" for a Laravel site
    // and the way back (Phase 3, 3c). Nexus changes the .env of a main checkout only after a
    // click (D44).
    case siteMail(host: String)
    case sendMailToNexus(host: String)
    case restoreMailSettings(host: String)
    // "Use Nexus…" of a Laravel site: the keys of the .env of the main checkout that do not use
    // Nexus, and the change that the user confirmed. nexusd changes the .env only after the copy.
    case useNexusInfo(host: String)
    case useNexus(UseNexusRequest)
    // The move from Herd (group 9). The plan only reads files.
    case herdMovePlan
    case moveFromHerd(HerdMoveRequest)
    // The services with their versions and problems for the MCP server (0.3.0). Also the tasks
    // that run. The app gets the same lists as events.
    case serviceList
    case tasks
    // The dump viewer. dumpList gives the request headers without their dumps. A place gives only
    // the requests and the blocks of that site or workspace. nil gives all. DumpPlace() gives the
    // requests without a site.
    case dumpList(place: DumpPlace?)
    // The dumps of one request with a number above afterNumber, in the order in which they
    // arrived. It answers with caughtDumps. A dump with a lower seq that arrives later has a
    // higher number. So it comes too.
    case requestDumps(request: String, afterNumber: Int)
    // The same with only the entries of these kinds. nexus dumps reads only the queries and the HTTP
    // calls of a request for their tags. So the trees of its dumps and log lines stay in nexusd. The
    // headers and the bodies of its HTTP calls stay there too.
    case requestEntries(request: String, afterNumber: Int, kinds: Set<CaughtDump.Kind>)
    case clearCaughtDumps(place: DumpPlace?)
    // number is the number of the dump in the store. A request without dumps goes from the list.
    case removeCaughtDump(number: Int)
    case removeDumpedRequest(id: String)
    // The web page of the dumps opens the file of a dump in the code editor of Settings > General.
    // nexusd opens only the file of a dump that it has, never a path of the request.
    case openCaughtDumpFile(number: Int)
    case setDumpSettings(DumpSettings)
    // newDumps gives the dumps of a place that came after a cursor of the store, in one read.
    // lastDumps gives the newest dumps of a place, at most limit, up to the cursor of a list. nil
    // reads up to the newest dump. Both answer with dumpBatch. A cursor of another epoch gives no
    // dumps and the current cursor. Before the load of the store both fail with
    // DumpList.notLoadedText. dumpPlace gives the place of a host of a site, an alias or a host of a
    // workspace, also as a URL.
    case newDumps(place: DumpPlace?, after: DumpCursor)
    case lastDumps(place: DumpPlace?, limit: Int, through: DumpCursor?)
    case dumpPlace(host: String)
    // The settings, the blocks of the place, receiving, problem and loaded without the requests.
    // nil gives the blocks of all places.
    case dumpState(place: DumpPlace?)
    // The public links (group 4). nexusd answers them from 4b on.
    case shares
    case sharePreview(host: String)
    case startShare(ShareStart)
    case stopShare(host: String)
    case stopAllShares(appQuit: Bool)
    case setShareDefaults(ShareOptions)
    case rebuildShare(host: String)
    case shareRequest(id: String)
    // Removes the requests of the public link of a host with their entries. nil removes the requests
    // of each link (group 4, 4f). The answer is done.
    case clearLinkRequests(host: String?)
    case checkOwnDomain(domain: String)
    case connectOwnDomain(domain: String)
    case cancelOwnDomain
    case disconnectOwnDomain
    // A request of a coding agent through nexus mcp. nexusd handles the request inside and names
    // the agent in activity.log.
    indirect case fromAgent(agent: String, request: NexusRequest)

    // The request that nexusd handles.
    public var inner: NexusRequest {
        guard case .fromAgent(_, let request) = self else {
            return self
        }

        return request.inner
    }
}

// Where a site sends its mail, for the Site screen. warning names a provider that can reach a real
// person, or TLS that the mail service does not offer. canSendToNexus shows "Send mail to Nexus…"
// and changes holds the keys that it writes. canRestore shows "Use the old mail settings…",
// because the .env has the comment lines of Nexus. problem holds the reason when the probe of the
// site failed.
public struct SiteMail: Codable, Sendable, Equatable {
    public let sendsToNexus: Bool
    public let warning: String?
    public let canSendToNexus: Bool
    public let problem: String?
    // The server or the provider that gets the mail when it is not the inbox of Nexus, for
    // example smtp.postmarkapp.com or the sendmail of macOS.
    public let destination: String?
    public let changes: [EnvKeyChange]
    public let canRestore: Bool
    // The active plugins of a WordPress site that send the mail themselves (Phase 4, 3h).
    public let mailPlugins: [WordPressMailPlugin]
    // The site sends to the inbox of Nexus with another SMTP user name, so its mails get no tag.
    // The app then adds the tag without a question (owner, 2026-11-12), but not after "Use the old
    // mail settings" (tagDeclined).
    public let missesTag: Bool
    public let tagDeclined: Bool

    public init(sendsToNexus: Bool, warning: String? = nil, canSendToNexus: Bool = false, problem: String? = nil, destination: String? = nil, changes: [EnvKeyChange] = [], canRestore: Bool = false, mailPlugins: [WordPressMailPlugin] = [], missesTag: Bool = false, tagDeclined: Bool = false) {
        self.sendsToNexus = sendsToNexus
        self.warning = warning
        self.canSendToNexus = canSendToNexus
        self.problem = problem
        self.destination = destination
        self.changes = changes
        self.canRestore = canRestore
        self.mailPlugins = mailPlugins
        self.missesTag = missesTag
        self.tagDeclined = tagDeclined
    }

    // A nexusd of an older build sends no changes and no canRestore until it restarts.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sendsToNexus = try container.decode(Bool.self, forKey: .sendsToNexus)
        warning = try container.decodeIfPresent(String.self, forKey: .warning)
        canSendToNexus = try container.decode(Bool.self, forKey: .canSendToNexus)
        problem = try container.decodeIfPresent(String.self, forKey: .problem)
        destination = try container.decodeIfPresent(String.self, forKey: .destination)
        changes = try container.decodeIfPresent([EnvKeyChange].self, forKey: .changes) ?? []
        canRestore = try container.decodeIfPresent(Bool.self, forKey: .canRestore) ?? false
        mailPlugins = try container.decodeIfPresent([WordPressMailPlugin].self, forKey: .mailPlugins) ?? []
        missesTag = try container.decodeIfPresent(Bool.self, forKey: .missesTag) ?? false
        tagDeclined = try container.decodeIfPresent(Bool.self, forKey: .tagDeclined) ?? false
    }
}

// A plugin, a mu-plugin, a theme or another file that can send the mail of WordPress itself. certain
// is false for code that only answers pre_wp_mail. Such code can also block each mail, as a plugin
// for a staging site does. WP-CLI can turn off only a plugin. A network plugin of a multisite needs
// --network.
public struct WordPressMailPlugin: Codable, Sendable, Hashable {
    public let folder: String
    public let name: String
    public let kind: WordPressMailPlugins.SourceKind
    public let certain: Bool

    public init(folder: String, name: String, kind: WordPressMailPlugins.SourceKind, certain: Bool = true) {
        self.folder = folder
        self.name = name
        self.kind = kind
        self.certain = certain
    }

    public var canTurnOff: Bool {
        certain && (kind == .plugin || kind == .networkPlugin)
    }

    // "the plugin WP Mail SMTP", "the theme shop", "the file mailer in mu-plugins" or "the file
    // vendor/mailer.php".
    public var description: String {
        switch kind {
        case .plugin, .networkPlugin: "the plugin \(name)"
        case .mustUse: "the file \(name) in mu-plugins"
        case .theme: "the theme \(name)"
        case .other: "the file \(name)"
        }
    }
}

// A key that "Send mail to Nexus" writes into a .env, with its new value. isNew means that the
// .env has no line for this key yet.
public struct EnvKeyChange: Codable, Sendable, Hashable {
    public let key: String
    public let value: String
    public let isNew: Bool

    public init(key: String, value: String, isNew: Bool) {
        self.key = key
        self.value = value
        self.isNew = isNew
    }
}

// What the Mail screen and nexus mail show. The inbox port is nil while the mail package is not
// installed. waiting counts the mails in the outbox, removed the mails that its limits removed
// since the last clear, and refused the mails that Mailpit refused for good.
public struct MailStatus: Codable, Sendable, Equatable {
    public let installed: Bool
    public let running: Bool
    public let receiving: Bool
    public let smtpPort: Int?
    public let inboxPort: Int?
    public let waiting: Int
    public let waitingBytes: Int
    public let removed: Int
    public let refused: Int
    public let outboxFolder: String
    public let settings: MailSettings

    public init(installed: Bool, running: Bool, receiving: Bool, smtpPort: Int?, inboxPort: Int?, waiting: Int, waitingBytes: Int, removed: Int, refused: Int, outboxFolder: String, settings: MailSettings) {
        self.installed = installed
        self.running = running
        self.receiving = receiving
        self.smtpPort = smtpPort
        self.inboxPort = inboxPort
        self.waiting = waiting
        self.waitingBytes = waitingBytes
        self.removed = removed
        self.refused = refused
        self.outboxFolder = outboxFolder
        self.settings = settings
    }
}

// What the Dumps screen and nexus dumps show. requests has the newest request first. The coding of
// the messages drops fractions of a second. So the app keeps this order and does not sort by
// started. cursor comes from the same moment as requests. newDumps after this cursor gives each
// dump that came after the list. loaded is false while nexusd did not load the requests of its last
// run yet. The list is then empty and has no cursor.
public struct DumpList: Codable, Sendable, Equatable {
    public static let notLoadedText = "nexusd loads the requests of its last run. Try again in a moment."

    public let requests: [DumpedRequest]
    public let settings: DumpSettings
    public let blocked: [DumpBlock]
    public let receiving: Bool
    public let problem: String?
    public let cursor: DumpCursor?
    public let loaded: Bool
    public let page: String?
    // The local hosts of the links that keep a list of the requests, sorted (group 4, 4f). The app
    // and the page show the list and the filter of a link also without a Catch switch. A list of an
    // older nexusd has none.
    public let linkHosts: [String]

    public init(requests: [DumpedRequest], settings: DumpSettings, blocked: [DumpBlock] = [], receiving: Bool, problem: String? = nil, cursor: DumpCursor? = nil, loaded: Bool = true, page: String? = nil, linkHosts: [String] = []) {
        self.requests = requests
        self.settings = settings
        self.blocked = blocked
        self.receiving = receiving
        self.problem = problem
        self.cursor = cursor
        self.loaded = loaded
        self.page = page
        self.linkHosts = linkHosts
    }

    // A list of an older nexusd has no cursor and no linkHosts. That nexusd sent a list only after
    // its load.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        requests = try container.decode([DumpedRequest].self, forKey: .requests)
        settings = try container.decode(DumpSettings.self, forKey: .settings)
        blocked = try container.decode([DumpBlock].self, forKey: .blocked)
        receiving = try container.decode(Bool.self, forKey: .receiving)
        problem = try container.decodeIfPresent(String.self, forKey: .problem)
        cursor = try container.decodeIfPresent(DumpCursor.self, forKey: .cursor)
        loaded = try container.decodeIfPresent(Bool.self, forKey: .loaded) ?? true
        page = try container.decodeIfPresent(String.self, forKey: .page)
        linkHosts = try container.decodeIfPresent([String].self, forKey: .linkHosts) ?? []
    }

    public var dumpCount: Int {
        requests.reduce(0) { $0 + $1.dumpCount }
    }

    public var state: DumpState {
        DumpState(settings: settings, blocked: blocked, receiving: receiving, problem: problem, loaded: loaded, page: page, linkHosts: linkHosts)
    }
}

// The parts of DumpList without the requests, for the banners of the Dumps screen. nexusd also
// compares it: a change of it sends the whole list to the watchers again. page is the URL of the
// web page of the dumps, nil while it does not run.
public struct DumpState: Codable, Sendable, Equatable {
    public static let pageMissingText = "The web page of the dumps does not run. The activity log of Nexus has the reason."

    public let settings: DumpSettings
    public let blocked: [DumpBlock]
    public let receiving: Bool
    public let problem: String?
    public let loaded: Bool
    public let page: String?
    // The local hosts of the links that keep a list of the requests (group 4, 4f).
    public let linkHosts: [String]

    public init(settings: DumpSettings, blocked: [DumpBlock] = [], receiving: Bool, problem: String? = nil, loaded: Bool = true, page: String? = nil, linkHosts: [String] = []) {
        self.settings = settings
        self.blocked = blocked
        self.receiving = receiving
        self.problem = problem
        self.loaded = loaded
        self.page = page
        self.linkHosts = linkHosts
    }

    // A state of an older nexusd has no linkHosts.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        settings = try container.decode(DumpSettings.self, forKey: .settings)
        blocked = try container.decode([DumpBlock].self, forKey: .blocked)
        receiving = try container.decode(Bool.self, forKey: .receiving)
        problem = try container.decodeIfPresent(String.self, forKey: .problem)
        loaded = try container.decode(Bool.self, forKey: .loaded)
        page = try container.decodeIfPresent(String.self, forKey: .page)
        linkHosts = try container.decodeIfPresent([String].self, forKey: .linkHosts) ?? []
    }
}

// A link as the app, nexus share list and the MCP server show it (group 4). url is nil while the
// link starts and after its end, because the address then does not work. endsAt is nil for "When
// I stop it". password is nil when the option is off. requestCount is nil when the list of the
// requests is off. usesVite says that the option of Vite applies (4e). liveBlocked is the text of
// an old Vite version. log is the log file of cloudflared.
public struct ShareInfo: Codable, Sendable, Hashable {
    public let host: String
    public let site: String
    public let workspace: String?
    public let url: String?
    public let state: ShareState
    public let options: ShareOptions
    public let started: Date
    public let endsAt: Date?
    public let password: String?
    public let visitors: Int
    public let lastVisit: Date?
    public let requestCount: Int?
    public let usesVite: Bool
    public let liveBlocked: String?
    public let log: String

    public init(
        host: String,
        site: String,
        workspace: String? = nil,
        url: String? = nil,
        state: ShareState,
        options: ShareOptions,
        started: Date,
        endsAt: Date? = nil,
        password: String? = nil,
        visitors: Int = 0,
        lastVisit: Date? = nil,
        requestCount: Int? = nil,
        usesVite: Bool = false,
        liveBlocked: String? = nil,
        log: String
    ) {
        self.host = host
        self.site = site
        self.workspace = workspace
        self.url = url
        self.state = state
        self.options = options
        self.started = started
        self.endsAt = endsAt
        self.password = password
        self.visitors = visitors
        self.lastVisit = lastVisit
        self.requestCount = requestCount
        self.usesVite = usesVite
        self.liveBlocked = liveBlocked
        self.log = log
    }

    // 4e: the link serves a build of the styles and scripts. The panel then has Build Again.
    public var buildsAssets: Bool {
        usesVite && options.viteMode == .build
    }
}

// What the confirm sheet needs (group 4). openLink is the link of the host when one is open.
// refusal is the text of a share that cannot start (4e). extraHosts holds the second local hosts
// that the link also serves (4c).
public struct SharePreview: Codable, Sendable, Equatable {
    public let host: String
    public let defaults: ShareOptions
    public let usesVite: Bool
    public let liveBlocked: String?
    public let refusal: String?
    public let warnings: [ShareWarning]
    public let extraHosts: [String]
    public let ownDomain: String?
    public let label: String?
    public let openLink: ShareInfo?

    public init(
        host: String,
        defaults: ShareOptions,
        usesVite: Bool = false,
        liveBlocked: String? = nil,
        refusal: String? = nil,
        warnings: [ShareWarning] = [],
        extraHosts: [String] = [],
        ownDomain: String? = nil,
        label: String? = nil,
        openLink: ShareInfo? = nil
    ) {
        self.host = host
        self.defaults = defaults
        self.usesVite = usesVite
        self.liveBlocked = liveBlocked
        self.refusal = refusal
        self.warnings = warnings
        self.extraHosts = extraHosts
        self.ownDomain = ownDomain
        self.label = label
        self.openLink = openLink
    }
}

// The start of a link (group 4). A nil value takes the default of Settings > Sharing. The app
// sends each value of the sheet. nexus share sends only the options of the command line.
public struct ShareStart: Codable, Sendable, Equatable {
    public let host: String
    public let duration: ShareDuration?
    public let password: Bool?
    public let hidesErrors: Bool?
    public let viteMode: ShareViteMode?
    public let keepsRequests: Bool?
    public let address: ShareAddressKind?
    public let label: String?

    public init(host: String, duration: ShareDuration? = nil, password: Bool? = nil, hidesErrors: Bool? = nil, viteMode: ShareViteMode? = nil, keepsRequests: Bool? = nil, address: ShareAddressKind? = nil, label: String? = nil) {
        self.host = host
        self.duration = duration
        self.password = password
        self.hidesErrors = hidesErrors
        self.viteMode = viteMode
        self.keepsRequests = keepsRequests
        self.address = address
        self.label = label
    }

    // A value of the start that is nil takes the default of Settings > Sharing.
    public func options(defaults: ShareOptions) -> ShareOptions {
        ShareOptions(
            duration: duration ?? defaults.duration,
            password: password ?? defaults.password,
            hidesErrors: hidesErrors ?? defaults.hidesErrors,
            viteMode: viteMode ?? defaults.viteMode,
            keepsRequests: keepsRequests ?? defaults.keepsRequests,
            address: address ?? defaults.address
        )
    }
}

// The details of one request of a link (group 4, 4f). The values of Cookie and Authorization are
// "Hidden by Nexus". requestBodyBytes is the size of the body. So the app can tell a body that is
// not text from a body that nginx did not keep and from no body.
public struct ShareRequestDetail: Codable, Sendable, Equatable {
    public let id: String
    public let requestHeaders: [ShareHeader]
    public let requestBody: String?
    public let requestBodyBytes: Int?
    public let requestBodyCut: Bool
    public let status: Int?
    public let responseHeaders: [ShareHeader]
    public let size: Int?

    public init(id: String, requestHeaders: [ShareHeader], requestBody: String? = nil, requestBodyBytes: Int? = nil, requestBodyCut: Bool, status: Int? = nil, responseHeaders: [ShareHeader], size: Int? = nil) {
        self.id = id
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.requestBodyBytes = requestBodyBytes
        self.requestBodyCut = requestBodyCut
        self.status = status
        self.responseHeaders = responseHeaders
        self.size = size
    }
}

public struct ShareHeader: Codable, Sendable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

// The own domain for Settings > Sharing and the setup sheet (group 4, 4h).
public struct OwnDomainInfo: Codable, Sendable, Hashable {
    public let domain: String
    public let tunnelName: String?
    public let state: OwnDomainState
    public let addresses: [String]

    public init(domain: String, tunnelName: String? = nil, state: OwnDomainState, addresses: [String] = []) {
        self.domain = domain
        self.tunnelName = tunnelName
        self.state = state
        self.addresses = addresses
    }

    // The state of domain. nil for another domain, for example for a setup that nexus share
    // started. So the sheet acts only on the setup of its own domain.
    public func state(of domain: String) -> OwnDomainState? {
        self.domain == domain ? state : nil
    }
}

// usesCloudflare is nil when 1.1.1.1 gave no answer (group 4, 4h).
public struct OwnDomainCheck: Codable, Sendable, Equatable {
    public let domain: String
    public let usesCloudflare: Bool?
    public let nameservers: [String]

    public init(domain: String, usesCloudflare: Bool?, nameservers: [String]) {
        self.domain = domain
        self.usesCloudflare = usesCloudflare
        self.nameservers = nameservers
    }
}

// keptRecords holds the records that Nexus did not delete. keptTunnel names the tunnel when
// Cloudflare refused the key of Nexus.
public struct OwnDomainRemoval: Codable, Sendable, Equatable {
    public let removedRecords: [String]
    public let keptRecords: [String]
    public let keptTunnel: String?

    public init(removedRecords: [String], keptRecords: [String], keptTunnel: String? = nil) {
        self.removedRecords = removedRecords
        self.keptRecords = keptRecords
        self.keptTunnel = keptTunnel
    }
}

public enum NexusResponse: Codable, Sendable, Equatable {
    case done(message: String)
    // A success with something in the message that the user has to see.
    case doneWithNotice(message: String)
    case services([ServiceStatus])
    case available([ManifestPackage])
    case installed([InstalledRuntime])
    case hosts([String])
    case sites([SiteInfo])
    case siteDefaults(SiteDefaults)
    case toggles([Toggle])
    case lines([String])
    case databases([DatabaseInstance])
    case databaseSizes([DatabaseSize])
    case rootCertificate(RootCertificateInfo)
    case portInUse(PortConflict)
    case invalidSettings(PHPSettingsError)
    case invalidSiteLines(SiteLinesError)
    // A task that stopped because the user asked for it. The message says what changed.
    case stopped(message: String)
    case failure(message: String)
    case tool(ToolCommand)
    // Nexus has no package of the tool. A link in bin/ then runs the next program on the PATH.
    case toolNotInstalled(message: String)
    case configuration(LaravelConfiguration)
    case siteDatabases([SiteDatabase])
    case databaseConnections([DatabaseConnectionInfo])
    case wordPressSite(WordPressSiteInfo)
    case wordPressCopySource(WordPressCopySource)
    case workspaceEnv([WorkspaceEnvKey])
    case workspaceSettings(WorkspaceSettings)
    case workspaceRemovals(WorkspaceRemovals)
    case oldWorkspaces(OldWorkspaceList)
    case oldWorkspaceNotices([OldWorkspacesNotice])
    case mergedWorkspaces(MergedWorkspaceList)
    case mergedWorkspaceNotices([MergedWorkspacesNotice])
    case dumps([DatabaseDump])
    case dumpInfo(DumpInfo)
    case restorePoints(RestorePointList)
    case restorePointPlaces([RestorePointPlace])
    case restorePointSaved(SavedRestorePoint)
    case wentBack(RestoredDatabase)
    case exported(ExportedDatabase)
    case restorePointSettings(RestorePointSettings)
    // nil when there is nothing to save.
    case commandDatabase(CommandDatabase?)
    case backgroundPreset([String])
    case mailStatus(MailStatus)
    case siteMail(SiteMail)
    case useNexusInfo(UseNexusInfo?)
    // nil when Herd has no configuration on this Mac.
    case herdMovePlan(HerdMovePlan?)
    case siteCreated(CreatedSite)
    case siteNotCreated(SiteCreationFailure)
    case backup(BackupInfo)
    case serviceList(ServiceList)
    case tasks(TaskList)
    case dumpList(DumpList)
    case caughtDumps([CaughtDump])
    case dumpBatch(DumpBatch)
    // host is the first host of the site or the workspace. A block of the list names this host.
    case dumpPlace(place: DumpPlace, host: String)
    case dumpState(DumpState)
    // The public links (group 4).
    case shares([ShareInfo])
    case share(ShareInfo)
    case sharePreview(SharePreview)
    case shareRequest(ShareRequestDetail)
    case ownDomainCheck(OwnDomainCheck)
    case ownDomainRemoval(OwnDomainRemoval)
}

// What the Site screen of a WordPress site shows (Phase 4, 3b). configFile is nil without a
// wp-config.php, and for Bedrock it names the .env. instance is the Nexus instance that DB_HOST
// names. databaseExists is nil when Nexus cannot check it, for example on a stopped instance. home
// and siteURL come from the options table of the database. The password is not in it. Without a
// wp-config.php, setUpDatabase and setUpInstance say what "Set up WordPress" makes.
// suggestedDBHost is the value that "Set DB_HOST" writes. url is the URL of Nexus for the site.
// configHome is WP_HOME of the configuration, from configHomeFile. urlPlan is what "Change the
// URLs" changes, and urlChange is the last change that "Undo…" can put back (3d). copyInstance is the Nexus instance
// that "Copy to Nexus…" copies the database to, when it is on a server that Nexus did not make.
// workspaceLines is set when git tracks wp-config.php and that file does not load
// wp-config-nexus.php, or when the lines are there but not committed (3e).
public struct WordPressSiteInfo: Codable, Sendable, Equatable {
    public let type: PHPProjectType
    public let version: String?
    public let configFile: String?
    public let database: String?
    public let dbHost: String?
    public let instance: String?
    public let databaseExists: Bool?
    public let home: String?
    public let siteURL: String?
    public let problem: String?
    public let setUpDatabase: String?
    public let setUpInstance: String?
    public let suggestedDBHost: String?
    // The user that "Set DB_HOST" writes with the password of the instance. Nil keeps the account.
    public let suggestedUser: String?
    public let url: String?
    public let configHome: String?
    public let configHomeFile: String?
    public let urlPlan: WordPressURLPlan?
    public let urlChange: WordPressURLChange?
    public let copyInstance: String?
    public let workspaceLines: WordPressWorkspaceLines?
    public let network: WordPressNetwork?

    public init(type: PHPProjectType, version: String? = nil, configFile: String? = nil, database: String? = nil, dbHost: String? = nil, instance: String? = nil, databaseExists: Bool? = nil, home: String? = nil, siteURL: String? = nil, problem: String? = nil, setUpDatabase: String? = nil, setUpInstance: String? = nil, suggestedDBHost: String? = nil, suggestedUser: String? = nil, url: String? = nil, configHome: String? = nil, configHomeFile: String? = nil, urlPlan: WordPressURLPlan? = nil, urlChange: WordPressURLChange? = nil, copyInstance: String? = nil, workspaceLines: WordPressWorkspaceLines? = nil, network: WordPressNetwork? = nil) {
        self.workspaceLines = workspaceLines
        self.network = network
        self.setUpDatabase = setUpDatabase
        self.setUpInstance = setUpInstance
        self.suggestedDBHost = suggestedDBHost
        self.suggestedUser = suggestedUser
        self.url = url
        self.configHome = configHome
        self.configHomeFile = configHomeFile
        self.urlPlan = urlPlan
        self.urlChange = urlChange
        self.copyInstance = copyInstance
        self.type = type
        self.version = version
        self.configFile = configFile
        self.database = database
        self.dbHost = dbHost
        self.instance = instance
        self.databaseExists = databaseExists
        self.home = home
        self.siteURL = siteURL
        self.problem = problem
    }
}

// The lines for workspaces in a wp-config.php that git tracks (Phase 4, 3e). missing: the file
// does not load wp-config-nexus.php. changes holds the change for the sheet. It is empty when only
// the line in .gitignore is missing. ignoreFile is the file that gets the line
// wp-config-nexus.php, or nil when git ignores that name already. uncommitted: the lines are there,
// but the last commit does not have them.
public struct WordPressWorkspaceLines: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case missing
        case uncommitted
    }

    public let state: State
    public let configFile: String
    public let changes: [TextChangeLine]
    public let ignoreFile: String?

    public init(state: State, configFile: String, changes: [TextChangeLine] = [], ignoreFile: String? = nil) {
        self.state = state
        self.configFile = configFile
        self.changes = changes
        self.ignoreFile = ignoreFile
    }
}

// A WordPress network (Phase 4, 3g). host is the host of the site in Nexus. sites is the number of
// its sites. example is the name of its second site, as in blog.shop.test or shop.test/blog.
// problem says why Nexus does not serve the names below the host of a network on subdomains.
public struct WordPressNetwork: Codable, Sendable, Equatable {
    public let host: String
    public let subdomains: Bool
    public let sites: Int
    public let example: String?
    public let problem: String?

    public init(host: String, subdomains: Bool, sites: Int, example: String? = nil, problem: String? = nil) {
        self.host = host
        self.subdomains = subdomains
        self.sites = sites
        self.example = example
        self.problem = problem
    }

    // The value of the row "Network" in the app and in nexus site wordpress.
    public var summary: String {
        let count = Count.text(sites, "site")
        let kind = subdomains ? "on subdomains" : "in subfolders"

        return example.map { "\(count) \(kind), for example \($0)" } ?? "\(count) \(kind)"
    }

    // The label of the example below the host, as blog in blog.shop.test.
    public var exampleLabel: String {
        example.flatMap { $0.hasSuffix(".\(host)") ? String($0.dropLast(host.count + 1)) : nil } ?? "blog"
    }

    public var servedText: String? {
        guard subdomains, problem == nil else {
            return nil
        }

        return "Nexus serves each name below \(host) with HTTPS, for example \(exampleLabel).\(host)."
    }
}

// The other server of a WordPress site and the Nexus instance that gets the copy (3d).
public struct WordPressCopySource: Codable, Sendable, Equatable {
    public let server: DatabaseServer
    public let database: String
    public let instance: String

    public init(server: DatabaseServer, database: String, instance: String) {
        self.server = server
        self.database = database
        self.instance = instance
    }
}

extension NexusResponse {
    // nexusd sends this when it cannot read a request, or when the request has a field or a value
    // that nexusd does not know. An example is nexus wp to the nexusd of 0.1.1 after an update,
    // until the app starts the new nexusd. Keep the text the same, because the nexus command and
    // the MCP server of each release compare it.
    public static let unreadableRequest = NexusResponse.failure(message: "nexusd could not read the request.")

    // What the nexus command and the MCP server show for unreadableRequest.
    public static let olderNexusdText = "The background service of Nexus (nexusd) still runs the previous version. It starts the new version when its current work ends. Run the command again in a minute. If you see this message again, open the Nexus app."
}

// The request has a field or a value that this build does not know. path names that field, for
// example startWorkspace.keepAwake. It holds no value, so no password goes to a log.
public struct UnknownRequestFields: Error, CustomStringConvertible {
    public let path: String

    public var description: String {
        "The request has a field or a value that this build does not know: \(path)."
    }
}

public enum NexusMessageCoding {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    // The decoder drops each field that it does not know. A settings type can also replace a value
    // that it does not know with its default. Then a newer nexus command or MCP server gets a change
    // that nexusd did not make. So the value is encoded again. Each field that the sender sent must
    // come back with the same value. A field that the sender left out is no problem. An older nexus
    // command sends fewer fields.
    public static func decodeWithoutLoss<Value: Codable>(_ type: Value.Type, from data: Data) throws -> Value {
        let value = try decode(type, from: data)
        let sent = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        let kept = try JSONSerialization.jsonObject(with: encode(value), options: .fragmentsAllowed)

        if let path = lostField(sent, in: kept, at: "") {
            throw UnknownRequestFields(path: path)
        }

        return value
    }

    // Returns the path of the first field of sent that kept does not hold. A null holds no value, so
    // it cannot get lost. A Set gives an array without a fixed order. So an element of sent can
    // match any element of kept when the order differs. Each element of kept matches only one time.
    private static func lostField(_ sent: Any, in kept: Any?, at path: String) -> String? {
        switch (sent, kept) {
        case (is NSNull, _):
            return nil
        case let (sent as [String: Any], kept as [String: Any]):
            return sent.sorted { $0.key < $1.key }.firstNonNil { key, value in
                lostField(value, in: kept[key], at: path.isEmpty ? key : "\(path).\(key)")
            }
        case let (sent as [Any], kept as [Any]):
            guard sent.count == kept.count else {
                return path
            }

            if zip(sent, kept).allSatisfy({ lostField($0, in: $1, at: path) == nil }) {
                return nil
            }

            var unmatched = kept

            for element in sent {
                guard let index = unmatched.firstIndex(where: { lostField(element, in: $0, at: path) == nil }) else {
                    return path
                }

                unmatched.remove(at: index)
            }

            return nil
        default:
            return (sent as? NSObject)?.isEqual(kept) == true ? nil : path
        }
    }
}
