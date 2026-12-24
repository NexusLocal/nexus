import AppKit
import NexusCore
import NexusIPC
import NexusMail
import NexusMCP
import NexusRuntime
import NexusSupervisor
import Observation
import ServiceManagement

enum SidebarItem: Hashable {
    case overview
    case site(String)
    case service(ServiceKind)
    case agents
    case commandLine
    case dumps
    case logs
    case packages
}

enum SheetKind: Identifiable {
    case newSite
    case importSite(backup: URL?)
    case addSite(folder: URL?, manyProjects: Bool)
    case editAliases(host: String)
    // source holds the server of a WordPress site for "Copy to Nexus…" (Phase 4, 3d).
    // dumpInto holds the database of a row on the Site screen for "Import dump…".
    case importDatabase(instance: String, source: WordPressCopySource? = nil, dumpInto: String? = nil)
    case portInUse(service: String, holder: PortHolder)
    // The old workspaces of a site (owner, 2026-11-15). A click on their notification opens it too.
    case oldWorkspaces(host: String)
    // The confirm sheet of a public link (group 4, decision 3). host is the first host of a site or
    // of a workspace.
    case share(host: String)
    // The move from Herd (group 9). The sheet shows the plan, the steps or the end of the move.
    case moveFromHerd
    case restorePoints(RestorePointScope)

    var id: String {
        switch self {
        case .newSite: "new-site"
        case .importSite: "import-site"
        case .addSite: "add-site"
        case .editAliases(let host): "aliases-\(host)"
        case .importDatabase(let instance, _, let dumpInto): "import-\(instance)\(dumpInto.map { "-\($0)" } ?? "")"
        case .portInUse(let service, _): "port-\(service)"
        case .oldWorkspaces(let host): "old-workspaces-\(host)"
        case .share(let host): "share-\(host)"
        case .moveFromHerd: "move-from-herd"
        case .restorePoints(let scope): "restore-points-\(scope.id)"
        }
    }
}

// The name of a new group, or the new name of a group. A new group from the menu of a site gets
// that site.
enum GroupNaming: Identifiable {
    case new(movingSite: String?)
    case rename(String)

    var id: String {
        switch self {
        case .new(let host): "new \(host ?? "")"
        case .rename(let name): "rename \(name)"
        }
    }
}

// A removal that waits for the confirmation of the user.
enum Removal: Identifiable {
    case site(SiteItem)
    case parkedFolder(ParkedFolder)
    case package(PackageItem)
    // dumpDays is the setting "Keep database dumps for" at the moment that the alert opened. It is
    // nil when the removal writes no dump.
    case workspace(WorkspaceInfo, of: SiteItem, dumpDays: Int?)

    var id: String {
        switch self {
        case .site(let site): "site \(site.host)"
        case .parkedFolder(let folder): folder.id
        case .package(let package): "package \(package.id)"
        case .workspace(let workspace, _, _): "workspace \(workspace.worktree)"
        }
    }
}

// The port is the one in use. nginx has two ports. So it is not always the first port of the
// service.
struct PortHolder {
    let port: Int
    let app: String
    let process: String
    let processNumber: Int
    let path: String
    // The path of processNumber. path belongs to the process on the port, which can be a child.
    let mainPath: String?
    let suggestedPort: Int
    // The app that must stop its own servers.
    let managerApp: String?
    let canStop: Bool
    // The name of the port in nexusd. The internal port of Mailpit is not on the screen, so the
    // number alone does not find it.
    var portKey: String?
}

// The settings that only the app uses. nexusd keeps the others. A chosen app is the path of its
// bundle. An added app is one that Nexus did not find itself.
enum AppPreference {
    static let pathLineInZprofile = "pathLineInZprofile"
    static let showInMenuBar = "showInMenuBar"
    static let showInDock = "showInDock"
    static let notifyServiceStops = "notifyServiceStops"
    static let notifyImportDone = "notifyImportDone"
    static let notifyWorkspaceReady = "notifyWorkspaceReady"
    static let notifyOldWorkspaces = "notifyOldWorkspaces"
    static let notifyNewMail = "notifyNewMail"
    static let notifyLinkStopped = "notifyLinkStopped"
    static let checkPackageUpdates = "checkPackageUpdates"
    static let installPackageUpdates = "installPackageUpdates"
    static let nexusdRestartBuild = "nexusdRestartBuild"
    static let nexusdRegistrationBuild = "nexusdRegistrationBuild"
    static let terminalApp = "terminalApp"
    static let editorApp = CodeEditors.preferenceKey
    static let addedTerminals = "addedTerminals"
    static let addedEditors = "addedEditors"
    static let addedDatabaseApps = "addedDatabaseApps"
    static let hiddenDatabaseApps = "hiddenDatabaseApps"
    static let hiddenWebServerNotice = "hiddenWebServerNotice"
    static let hiddenHerdMoveNotice = "hiddenHerdMoveNotice"
    static let hiddenMoveNotices = "hiddenMoveNotices"
    static let herdMovedText = "herdMovedText"
    static let mysqlApp = "mysqlApp"
    static let postgresqlApp = "postgresqlApp"
    static let mongodbApp = "mongodbApp"
    static let firstRunDone = "firstRunDone"
    static let keptTestDatabases = "keptTestDatabases"
    static let mailAppearance = "mailAppearance"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showInMenuBar: true,
            showInDock: true,
            notifyServiceStops: true,
            notifyImportDone: true,
            notifyWorkspaceReady: true,
            notifyOldWorkspaces: true,
            notifyLinkStopped: true,
            checkPackageUpdates: true,
            installPackageUpdates: true,
        ])
    }

    static func isOn(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }
}

// nexusd does not answer, or it sends events that this app cannot read. The second means that
// nexusd has another version, for example when it did not start again after an update.
enum NexusdProblem: Equatable {
    case unreachable(String)
    case otherVersion(String)
}

enum ActionPlace {
    case window
    case menuBar
    case settings
    case firstRun
    // Nexus started the service itself. A port in use then shows in a banner and not in a sheet.
    case background
}

enum RequestOutcome {
    case answer(NexusResponse)
    case failure(String)
    case portInUse(PortConflict)
}

// A request to nexusd that failed. The place decides where the app shows it: an alert in the
// window, in the settings or in the first run, or a row in the menu bar panel. folder gives the
// alert the button Show in Finder.
struct ActionFailure: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let place: ActionPlace
    var folder: String? = nil
}

struct AppSettings {
    var terminals: [AppChoice] = []
    var terminal = ""
    var editors: [AppChoice] = []
    var editor = ""
    var defaultServer = "nginx"
    var defaultPHP = "newest"
    var defaultNode: String?
    var defaultWordPress = WordPressDefaults()
    var newInstanceAccount = DatabaseAccount.newInstance
    var databaseApps: [AppChoice] = []
    var mysqlApp = ""
    var postgresqlApp = ""
    var mongodbApp = ""
    var tld = NexusVariant.current.tld
    var lanAccess = false
    var devServerStop = DevServerStop.standard
    var shareDefaults = ShareOptions.standard
    var ownDomain: OwnDomainInfo?
}

// Everything that the screens show. Sample data fills it until each area is connected to nexusd.
// The services come from nexusd since part 6b. Without a client, the model only holds sample data.
@Observable
final class AppModel {
    var selection: SidebarItem? = .overview {
        didSet {
            if selection != oldValue {
                ActivityTracker.log.write("screen", selection.map { "\($0)" } ?? "none")
                showsPackageCheck = false
                markedRow = nil
                sharePanelHost = nil
            }
        }
    }
    var selectedVersion: [ServiceKind: String] = [:]
    // The workspace or the database that a click on a notification marked. The mark stays until
    // another screen shows.
    var markedRow: NotificationTarget?
    var sheet: SheetKind? {
        didSet {
            if let sheet {
                ActivityTracker.log.write("sheet", sheet.id)
            }
        }
    }
    var groupNaming: GroupNaming?
    var removal: Removal?
    // The worktrees of the workspaces that nexusd removes now. Their rows show "Removing".
    var removingWorktrees: Set<String> = []
    // The public links (group 4, 4g). startingShares holds each host whose start this app sent and
    // that has no answer yet. shareFailures holds the reason of each start of this app that failed.
    // It stays until the next start or OK. sharePanelHost is the host whose Share panel shows.
    var startingShares: Set<String> = []
    var shareFailures: [String: String] = [:]
    var rebuildingShares: Set<String> = []
    var sharePanelHost: String?
    // A stop during a start gives a failure that the user asked for. So the app does not show it.
    // shareStartTokens holds the newest start of each host. The answer of an older start of that
    // host then changes nothing.
    @ObservationIgnored var cancelledStarts: Set<String> = []
    @ObservationIgnored var shareStartTokens: [String: UUID] = [:]
    // The state of each link of the last site list, by host and start time. It is nil until the
    // first list after the launch. It stays over a new connection to nexusd. So the end at a
    // restart of nexusd gets its notification.
    @ObservationIgnored var knownLinkStates: [String: ShareState]?
    var search = ""
    var siteEntries: [SiteEntry] = [] {
        didSet {
            showLinks(of: siteEntries)
        }
    }
    // The links of the sites and the workspaces by host, also an ended link. hasActivePublicLink
    // says that a link starts or is open. Each new list of sites makes them once (group 4, 4g).
    var publicLinksByHost: [String: ShareInfo] = [:]
    var hasActivePublicLink = false
    // The last site list of nexusd, and the order that the sidebar shows. A change of the order
    // shows at once and goes back to the list of nexusd when nexusd refuses it.
    var siteList: SiteList?
    var siteLayout: [SiteLayoutEntry] = []
    var services: [ServiceVersion] = []
    var databaseLists: [String: [DatabaseItem]] = [:]
    var databaseListProblems: [String: String] = [:]
    // The restore points of all databases, the newest first. The keys of the four lists below are
    // RestorePointTarget.key. savedTargets shows "Restore point saved" for a moment. goingBack holds the
    // point until nexusd answers. shownRestorePoints is the database that the open sheet shows.
    var restorePoints: [RestorePoint] = []
    var savedTargets: Set<String> = []
    var goingBack: [String: RestorePoint] = [:]
    var restorePointResults: [String: RestorePointResult] = [:]
    var shownRestorePoints: String?
    var restorePointSettings = RestorePointSettings()
    var finishedExport: FinishedExport?
    var stoppedByStopAll: [String] = []
    var otherWebServers: [String] = []
    var hiddenWebServerNotice = Set(UserDefaults.standard.stringArray(forKey: AppPreference.hiddenWebServerNotice) ?? [])
    // The move from Herd or Valet (group 9). herdFound comes from a check of one file of each app, so
    // it costs almost nothing. The plan comes from nexusd. A run stays after its end until the sheet
    // closes. The task list drops a task at its end. So herdMoveTask keeps the last state of its
    // steps. herdMovedText is the text of the notice after a move that ended well. It stays until OK.
    var herdFound = false
    var foundMoveSource: MoveSource?
    var herdMovePlan: HerdMovePlan?
    var herdMovePlanProblem: String?
    var loadingHerdMovePlan = false
    var herdMoveRun: HerdMoveRun?
    var herdMoveTask: TaskInfo?
    // The apps whose notice the user closed, by MoveSource. The notice of Local can follow a move
    // from Herd.
    var hiddenMoveNotices = AppModel.loadHiddenMoveNotices()
    var herdMovedText = UserDefaults.standard.string(forKey: AppPreference.herdMovedText)
    // The ports of Nexus that a running Herd also listens on (decision 5 of group 12). nexusd checks
    // each minute.
    var herdPorts: [Int] = []
    // The ports that Herd held when Quit Herd worked. nexusd sends them until its next check.
    @ObservationIgnored var herdQuitPorts: [Int]?
    // The warning shows only after a move from Herd. The app reads the folder of the moves when
    // the ports change, and not at each redraw of the Overview.
    var herdMoveReportExists = false
    var quittingHerd = false
    @ObservationIgnored var herdMovePlanLoaded: Date?
    var nexusdProblem: NexusdProblem? {
        didSet {
            if let nexusdProblem, nexusdProblem != oldValue {
                ActivityTracker.log.write("nexusd", "\(nexusdProblem)")
            }
        }
    }
    var waitsForNewNexusd: Bool {
        versionCheck.waitsForNewNexusd
    }
    var restartsForNewBuild: Bool {
        versionCheck.restartRuns
    }
    @ObservationIgnored private var deadlineRestart: (time: Date, timer: Task<Void, Never>)?
    @ObservationIgnored private var pendingStarts: Set<String> = []
    @ObservationIgnored var updatesWaitForNewNexusd = false
    // Read once at the launch. A later read could see the nexusd file of a newer build.
    private static let appIdentity = NexusVersion.identity()
    private var versionCheck = NexusdVersionCheck(appBuild: appIdentity, lastRestartBuild: UserDefaults.standard.string(forKey: AppPreference.nexusdRestartBuild))
    @ObservationIgnored private var nexusdPriorityChecked = false
    // Grows after each change to a WordPress site. The Mail section then checks the site again.
    var wordPressChanges = 0
    // The message whose details a window shows (owner, 2026-11-07).
    var errorReport: ErrorReport?
    var failure: ActionFailure? {
        didSet {
            if let failure {
                ActivityTracker.log.write("alert", "\(failure.title): \(failure.message)")
            }
        }
    }
    // A download of the first run can fail after the user clicked "Done". The window then shows
    // its failure.
    var firstRunIsOpen = false
    // The state that a switch shows while nexusd works: the id of a service, a toggle key or the
    // LAN key.
    var switching: [String: Bool] = [:]
    // The custom php.ini lines of each PHP version (D60) and the custom nginx or Apache lines of
    // each host (owner, 2026-11-14).
    var settingsDrafts = LinesDrafts()
    var siteLinesDrafts = LinesDrafts()
    var packages: [PackageItem] = []
    var activities: [ActivityItem] = []
    var packagesChecked = ""
    // The manifest, the installed runtimes and the tasks of nexusd (part 6f). The packages and
    // the activities come from them. The reason of a failed update check shows on the Packages
    // screen and in the first run. The reason of a failed read of the installed packages shows
    // there too. The first run waits until one read of the installed packages worked.
    var manifestPackages: [ManifestPackage] = []
    var installedRuntimes: [InstalledRuntime] = []
    var installedLoaded = false
    var tasks: [TaskInfo] = []
    // The new site of the New site sheet (3m). It stays after the sheet closes, so the sheet shows
    // its steps, its failure or the password of WordPress again.
    var newSiteRun: NewSiteRun?
    var packagesProblem: String?
    var installedProblem: String?
    var checkingPackages = false
    // A check that the user starts with a click shows its result until "OK" or until another screen
    // shows. The updates of the last check stay as they were, also while they install.
    var showsPackageCheck = false
    var checkedUpdates: [PackageItem] = []
    var restartingServices: Set<String> = []
    @ObservationIgnored var lastPackageCheck: Date?
    // The packages that wait for the start of their download. The imports that run, by
    // instance and name. The import sheet shows the end of the import that it started.
    var startingDownloads: Set<String> = []
    var runningImports: Set<String> = []
    var importInSheet: String?
    var importResults: [String: ImportResult] = [:]
    // "Use Nexus…" of a Laravel site, by host. A run stays after a stop or a failure until the
    // sheet closes. The done message stays until OK or until the Site screen goes.
    var useNexusRuns: [String: UseNexusRun] = [:]
    var useNexusInSheet: String?
    var useNexusDone: [String: DoneMessage] = [:]
    // Grows after each change. The Site screen then reads the plan and the databases again.
    var useNexusChanges = 0
    var settings = AppSettings()
    // Settings (part 6g). The dev TLD that nexusd changes to now, the root CA that nexusd
    // reported last, and the answer of a finished uninstall.
    var changingTLD: String?
    var rootCertificate: RootCertificateInfo?
    var uninstalled: String?
    var notificationsBlocked = false
    var notificationsAllowed = false
    // The PATH setting is the line in ~/.zshrc (D39). The app reads the file again before it
    // shows the setting. So a change by hand shows too.
    var pathSetting = ShellPathLine.State.off
    var pathSettingProblem: String?
    var otherShellCommands: [OtherCommand] = []
    @ObservationIgnored var shellCommandsCheck: Task<Void, Never>?
    @ObservationIgnored var shellCommandsStamp: [Double]?
    // The mail service (Phase 3): the outbox and the settings from nexusd, the inbox of Mailpit
    // with its filter, and the mail that the Mail screen shows. The notifications remember the
    // newest mail that they saw.
    var mailStatus: MailStatus?
    var mails: [MailpitAPI.Summary] = []
    var mailCount = 0
    var mailTags: [String] = []
    var mailFilter: String?
    var mailFilterWorkspaces: [String] = []
    var openMailID: String?
    var openMail: MailpitAPI.Message?
    var mailProblem: String?
    @ObservationIgnored var newestNotifiedMail: String?
    // The dump viewer (part 8). The requests of nexusd keep its order. The state is nil until the
    // first list of nexusd. A change shows its new settings while nexusd works on it. The values of
    // the filter are stored, so a draw does not filter and count again. The app loads the dumps of
    // the open request only while the Dumps screen shows.
    var dumpRequests: [DumpedRequest] = []
    var dumpState: DumpState?
    var pendingDumpSettings: DumpSettings?
    var dumpFilter: DumpFilterChoice?
    var visibleDumpRequests: [DumpedRequest] = []
    var visibleDumpCount = 0
    var dumpPlaceChoices: [DumpPlaceChoice] = []
    // The requests by id, and the jobs of the workers by their uuid with the newest try. The links
    // between a job row, its job and the request that queued it read these.
    var dumpRequestsByID: [String: DumpedRequest] = [:]
    var dumpJobsByUUID: [String: DumpedRequest] = [:]
    var openDumpRequestID: String?
    var openDumpRequest: DumpedRequest?
    // The views read openEntries. setOpenDumps changes both.
    @ObservationIgnored var openDumps: [ShownDump] = []
    var openEntries = OpenEntries()
    // The tab that the user chose last. A request without that kind shows its first tab, and the
    // next request with that kind shows it again.
    var chosenDumpTab = DumpEntryTab.dumps
    var openDumpsProblem: String?
    // The detail of the open request of a public link: its headers, its body and its answer (group 4,
    // 4f). A new open drops the answer of an earlier one through linkDetailGeneration.
    var openLinkDetail: ShareRequestDetail?
    var openLinkDetailProblem: String?
    var dumpLinkChoices: [DumpFilterChoice] = []
    @ObservationIgnored var linkDetailGeneration = 0
    @ObservationIgnored var linkDetailID: String?
    var loadingDumps = false
    @ObservationIgnored var requestedLastNumber: Int?
    @ObservationIgnored var dumpLoadGeneration = 0
    @ObservationIgnored var showsDumps = false
    // The coding agents and their entry of Nexus. They need no nexusd.
    var agents = AgentsModel(setup: nil)
    // The Logs screen reads the log files of the apps itself (group 7).
    var logs = LogsModel()
    // The project folders whose tests keep the development database after "Keep it as it is".
    var keptTestDatabases = Set(UserDefaults.standard.stringArray(forKey: AppPreference.keptTestDatabases) ?? [])

    @ObservationIgnored private(set) var client: NexusClient?
    @ObservationIgnored private var feed: NexusEventFeed?
    @ObservationIgnored private var finishedSwitches: Set<String> = []
    @ObservationIgnored private var announcedPackages: [String]?
    // A workspace that got ready while the app had no connection gives no notification.
    @ObservationIgnored private var sitesSinceConnection = false

    // A debug build with the launch argument --sample shows only sample data, for a check of
    // the screens against the design.
    static func forLaunch() -> AppModel {
        AppPreference.registerDefaults()

        #if DEBUG
        if CommandLine.arguments.contains("--sample") {
            return sample()
        }
        #endif

        let model = sample()
        model.rootCertificate = nil
        model.services = []
        model.siteEntries = []
        model.settingsDrafts = LinesDrafts()
        model.siteLinesDrafts = LinesDrafts()
        model.packages = []
        model.restorePoints = []
        model.activities = []
        model.packagesChecked = ""
        model.mails = []
        model.mailCount = 0
        model.mailTags = []
        model.mailStatus = nil
        model.openMailID = nil
        model.openMail = nil
        model.dumpRequests = []
        model.dumpState = nil
        model.visibleDumpRequests = []
        model.visibleDumpCount = 0
        model.dumpPlaceChoices = []
        model.dumpLinkChoices = []
        model.dumpRequestsByID = [:]
        model.dumpJobsByUUID = [:]
        model.agents = AgentsModel(setup: .standard)
        model.findApps()
        model.findOtherWebServers()
        model.findHerd()

        // An app that the user installs or removes while Nexus runs then shows in the lists.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak model] _ in
            MainActor.assumeIsolated {
                model?.findApps()
                model?.findOtherWebServers()
                model?.findHerd()
            }
        }

        // This copy quits after the question. A restart of nexusd from here would use up the one
        // restart of this build, and the copy in Applications could then not restart nexusd.
        if !MoveToApplications.willAsk {
            model.watchNexusd()
            model.watchPackageUpdates()
            model.watchNewMail()
            model.watchOldWorkspaces()
            // A newer Nexus can have read tools without an allow rule of Claude Code (group 4, 4f).
            Task { await model.agents.addNewReadRules() }
        }

        return model
    }

    var isLive: Bool {
        client != nil
    }

    var allSites: [SiteItem] {
        siteEntries.flatMap(\.sites)
    }

    var groupNames: [String] {
        siteEntries.compactMap { entry in
            guard case .group(let group) = entry else {
                return nil
            }

            return group.name
        }
    }

    var blockedServices: [(service: ServiceVersion, holder: PortHolder)] {
        services.compactMap { service in service.problem?.portHolder.map { (service, $0) } }
    }

    func isStarting(_ service: ServiceVersion) -> Bool {
        switching[service.id] == true && !service.isActive
    }

    func startAfterFirstRun(_ ids: Set<String>) {
        pendingStarts = ids
        startPendingServices()
    }

    // A failed download must not start its service at a later install.
    func forgetPendingStart(of package: PackageItem) {
        if let id = package.serviceID {
            pendingStarts.remove(id)
        }
    }

    // A service exists only after its download. So each event of nexusd checks the list again.
    private func startPendingServices() {
        for service in services where pendingStarts.contains(service.id) {
            pendingStarts.remove(service.id)

            if !service.isActive {
                setRunning(true, service: service, from: .background)
            }
        }
    }

    var hasActiveService: Bool {
        services.contains(where: \.isActive)
    }

    var runningSummary: String {
        let running = services.filter(\.isRunning).count
        let problems = services.filter { $0.problem != nil }.count
        let summary = "\(running) of \(services.count) services running"

        return problems == 0 ? summary : "\(summary) · \(Count.text(problems, "problem"))"
    }

    var updateCount: Int {
        packages.filter(\.hasUpdate).count
    }

    var installedPHPVersions: [String] {
        services.filter { $0.kind == .php }.map { $0.name.replacingOccurrences(of: "PHP ", with: "") }
    }

    // Node is no service. So the lines come from the installed packages, from old to new.
    var installedNodeVersions: [String] {
        let lines = isLive
            ? installedRuntimes.filter { $0.name == "node" }.map(\.line)
            : packages.filter { $0.package == "node" && $0.isInstalled }.map(\.line)

        return lines.sorted { VersionLine.isOlder($0, than: $1) }
    }

    var databaseInstances: [ServiceVersion] {
        services.filter(\.kind.isDatabase)
    }

    // The id and the port of each instance. A task of the Site screen has this text in its id. So
    // it loads again after a change of a port.
    var databaseInstancePorts: String {
        Self.instancePorts(databaseInstances)
    }

    var redisInstancePorts: String {
        Self.instancePorts(versions(of: .redis))
    }

    private static func instancePorts(_ instances: [ServiceVersion]) -> String {
        instances.map { "\($0.id):\($0.ports.first?.number ?? 0)" }.joined(separator: ",")
    }

    func versions(of kind: ServiceKind) -> [ServiceVersion] {
        services.filter { $0.kind == kind }
    }

    func site(_ host: String) -> SiteItem? {
        allSites.first { $0.host == host }
    }

    func service(_ id: String) -> ServiceVersion? {
        services.first { $0.id == id }
    }

    func health(of kind: ServiceKind) -> Health {
        let healths = versions(of: kind).map(\.health)

        if healths.contains(.failed) {
            return .failed
        }

        if healths.contains(.attention) {
            return .attention
        }

        return healths.contains(.running) ? .running : .stopped
    }

    func problemVersion(of kind: ServiceKind) -> ServiceVersion? {
        versions(of: kind).first { $0.health == .attention || $0.health == .failed }
    }

    func show(_ service: ServiceVersion) {
        selectedVersion[service.kind] = service.id
        selection = .service(service.kind)
    }

    func isSwitchedOn(_ service: ServiceVersion) -> Bool {
        switching[service.id] ?? service.isActive
    }

    func setRunning(_ running: Bool, service: ServiceVersion, from place: ActionPlace = .window) {
        guard client != nil else {
            setSampleRunning(running, service: service.id)
            return
        }

        let id = service.id
        switching[id] = running
        finishedSwitches.remove(id)

        send(
            running ? .start(service: id) : .stop(service: id),
            failure: running ? "\(service.name) did not start" : "\(service.name) did not stop",
            place: place
        ) { [weak self] succeeded in
            self?.finishSwitch(id, succeeded: succeeded, current: self?.service(id)?.isActive)
        }
    }

    // A space is not part of a service id. So a toggle key is never the key of a service.
    private static func toggleKey(_ toggle: ToggleItem, of service: ServiceVersion) -> String {
        "\(service.id) \(toggle.name)"
    }

    private static let lanKey = "settings lan"

    func isToggleOn(_ toggle: ToggleItem, of service: ServiceVersion) -> Bool {
        switching[Self.toggleKey(toggle, of: service)] ?? toggle.enabled
    }

    // nexusd changes the configuration and reloads PHP or restarts the webserver. A module or an
    // extension that another one needs changes with it. The next event shows that.
    func setToggle(_ toggle: ToggleItem, of service: ServiceVersion, to enabled: Bool) {
        guard client != nil else {
            setSampleToggle(toggle.name, of: service.id, to: enabled)
            return
        }

        let request: NexusRequest
        if let server = service.webServer {
            request = .setModule(server: server, name: toggle.name, enabled: enabled)
        } else {
            request = .setExtension(php: service.line, name: toggle.name, enabled: enabled)
        }

        let key = Self.toggleKey(toggle, of: service)
        let serviceID = service.id
        let name = toggle.name
        switching[key] = enabled
        finishedSwitches.remove(key)

        send(request, failure: "\(toggle.name) did not turn \(enabled ? "on" : "off") for \(service.name)", place: .window) { [weak self] succeeded in
            self?.finishSwitch(key, succeeded: succeeded, current: self?.service(serviceID)?.toggles.first { $0.name == name }?.enabled)
        }
    }

    private func setSampleToggle(_ name: String, of id: String, to enabled: Bool) {
        guard let index = services.firstIndex(where: { $0.id == id }),
              let toggle = services[index].toggles.firstIndex(where: { $0.name == name }) else {
            return
        }

        services[index].toggles[toggle].enabled = enabled
    }

    var isLANAccessOn: Bool {
        switching[Self.lanKey] ?? settings.lanAccess
    }

    func setLANAccess(_ enabled: Bool) {
        guard client != nil else {
            settings.lanAccess = enabled
            return
        }

        switching[Self.lanKey] = enabled
        finishedSwitches.remove(Self.lanKey)

        send(.lan(enabled: enabled), failure: enabled ? "Other devices did not get access to the sites" : "Other devices still have access to the sites", place: .settings) { [weak self] succeeded in
            self?.finishSwitch(Self.lanKey, succeeded: succeeded, current: self?.settings.lanAccess)
        }
    }

    // PHP checks the lines first (D60). A refused line keeps the draft and shows the error, so
    // the user can correct the line.
    func saveCustomSettings(of service: ServiceVersion) {
        let id = service.id
        let lines = settingsDrafts.lines(of: id, saved: service.customSettings)

        guard client != nil else {
            showSavedCustomSettings(lines, of: id)
            return
        }

        settingsDrafts.saving.insert(id)

        Task {
            let response = await perform(.setCustomSettings(php: service.line, lines: lines), failure: "\(service.name) did not get the new settings", place: .window)
            settingsDrafts.saving.remove(id)

            switch response {
            case .invalidSettings(let error):
                settingsDrafts.errors[id] = SettingsError(line: error.line, message: error.message)
            case .done:
                showSavedCustomSettings(lines, of: id)
            default:
                break
            }
        }
    }

    // The next event of nexusd has the same lines. Until then the editor shows the saved lines.
    private func showSavedCustomSettings(_ lines: [String], of id: String) {
        settingsDrafts.finishSave(of: id, lines: lines)

        if let index = services.firstIndex(where: { $0.id == id }) {
            services[index].customSettings = lines
        }
    }

    // True when the service runs again. A failure shows its alert. The service screen shows
    // "Restarting…" until the restart ends, also after the user left the screen and came back.
    func restart(_ service: ServiceVersion) async -> Bool {
        restartingServices.insert(service.id)
        defer { restartingServices.remove(service.id) }

        return await perform(.restart(service: service.id), failure: "\(service.name) did not restart", place: .window) != nil
    }

    func stopAllServices() {
        send(.stopAll, failure: "Nexus did not stop all services", place: .window)
    }

    func startStoppedServices() {
        send(.startStopped, failure: "Nexus did not start the stopped services", place: .window)
    }

    // launchd starts nexusd again from the app, so it gets the version of the app. The event feed
    // then connects again. The services stop and start with nexusd.
    @discardableResult
    func restartNexusd(from place: ActionPlace) async -> Bool {
        let kickstart = Command(executable: URL(filePath: "/bin/launchctl"), arguments: ["kickstart", "-k", "gui/\(getuid())/\(NexusIdentifiers.daemon)"])

        do {
            try await CommandRunner.run(kickstart)
            return true
        } catch {
            failure = ActionFailure(title: "Nexus did not start its background service again", message: ErrorText.plain(error), place: place)
            return false
        }
    }

    private func setSampleRunning(_ running: Bool, service id: String) {
        guard let index = services.firstIndex(where: { $0.id == id }) else {
            return
        }

        services[index].health = running ? .running : .stopped
        services[index].since = running ? Date.now.clockTime : nil
        services[index].problem = nil
    }

    func databases(of service: ServiceVersion) -> [DatabaseItem] {
        client == nil ? service.databases : databaseLists[service.id] ?? []
    }

    // The list loads without a click of the user. So a failure shows in the list and not in an
    // alert. A failure of an instance that stopped in the meantime does not show. A stopped
    // instance shows no databases.
    func loadDatabases(of service: ServiceVersion) {
        let id = service.id

        guard isLive, service.kind.isDatabase, service.isActive else {
            databaseLists[id] = nil
            databaseListProblems[id] = nil
            return
        }

        Task {
            switch await outcome(of: .databaseSizes(instance: id)) {
            case .answer(.databaseSizes(let sizes)):
                databaseLists[id] = sizes.map { DatabaseItem(name: $0.name, usedBy: $0.usedBy?.joined(separator: ", "), size: $0.bytes.formatted(.byteCount(style: .file))) }
                databaseListProblems[id] = nil
            case .failure(let message):
                databaseListProblems[id] = self.service(id)?.isActive == true ? message : nil
            default:
                break
            }
        }
    }

    // A database, Redis and the inbox of Mailpit get their new port at a start. So a running one
    // starts again. nginx, Apache, DNS and the SMTP port of the mail service move at once.
    func changePort(_ port: ServicePort, of service: ServiceVersion, to number: Int, place: ActionPlace = .window) {
        Task {
            guard await perform(.setPort(service: port.key, port: number), failure: "\(service.name) did not get port \(number)", place: place) != nil else {
                return
            }

            if service.isActive, service.kind.isDatabase || service.kind == .redis || service.kind == .mail && port.key != ServiceID.smtpPortKey {
                await perform(.restart(service: service.id), failure: "\(service.name) did not restart", place: place)
            }
        }
    }

    func changeAccount(of service: ServiceVersion, to account: DatabaseAccount) {
        Task {
            guard await perform(.setAccount(instance: service.id, account: account), failure: "The account of \(service.name) did not change", place: .window) != nil else {
                return
            }

            loadDatabases(of: service)
        }
    }

    func start(_ service: ServiceVersion, movingPortOf holder: PortHolder, to number: Int) {
        guard let key = holder.portKey ?? (service.ports.first(where: { $0.number == holder.port }) ?? service.ports.first)?.key else {
            return
        }

        Task {
            guard await perform(.setPort(service: key, port: number), failure: "\(service.name) did not get port \(number)", place: .window) != nil else {
                return
            }

            await perform(.start(service: service.id), failure: "\(service.name) did not start", place: .window)
        }
    }

    func runningApp(of holder: PortHolder) -> NSRunningApplication? {
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == holder.app && $0.processIdentifier != ownProcess }
    }

    func stopTitle(of holder: PortHolder) -> String {
        runningApp(of: holder) == nil ? "Stop \(holder.process)" : "Quit \(holder.app)"
    }

    // The free MAMP uses the same folder as MAMP PRO. So the manager app can be missing.
    func managerAppURL(of holder: PortHolder) -> URL? {
        holder.managerApp.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    func openManagerApp(of holder: PortHolder) {
        guard let app = managerAppURL(of: holder) else {
            return
        }

        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    // An app quits as a user would quit it. A Homebrew service stops with brew services stop,
    // because launchd starts it again after a SIGTERM (Phase 3, 3a). Another program that is not
    // an app gets SIGTERM on its main process. The start then waits up to 10 seconds for the port.
    // A server that an earlier nexusd left behind belongs to "Nexus". This app must not quit itself
    // then. The program can end while the sheet is open. Another program can then get its number.
    // So the path of the number is read again before the stop. For a process with another path
    // nothing stops. The answer is then false. Without a process the program ended. The start then
    // goes on. beforeStop runs before the first wait. The answer comes after the start. So a button
    // can refuse a second click for the whole action.
    func stop(_ holder: PortHolder, andStart service: ServiceVersion, beforeStop: () -> Void = {}) async -> Bool {
        guard client != nil else {
            beforeStop()
            setSampleRunning(true, service: service.id)
            return true
        }

        let pid = pid_t(holder.processNumber)
        let check = PortInspector.program(at: pid, recordedPath: holder.mainPath)

        guard check != .other else {
            return false
        }

        beforeStop()

        if check == .same, await !stopProgram(holder, pid: pid) {
            return true
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while !PortInspector.isFree(holder.port), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }

        await perform(.start(service: service.id), failure: "\(service.name) did not start", place: .window)
        return true
    }

    // Returns false after a failure. The window then shows it.
    private func stopProgram(_ holder: PortHolder, pid: pid_t) async -> Bool {
        if let app = runningApp(of: holder) {
            app.terminate()
            return true
        }

        if let job = await LaunchdJob.of(pid: pid), let formula = job.homebrewFormula {
            do {
                try await job.stopHomebrewService(executable: holder.path)
                return true
            } catch {
                failure = ActionFailure(title: "brew services stop \(formula) failed", message: ErrorText.plain(error), place: .window)
                return false
            }
        }

        // The search of the job takes a moment. So the path is read again just before the signal.
        if let mainPath = holder.mainPath, PortInspector.runs(pid, path: mainPath) {
            kill(pid, SIGTERM)
        }

        return true
    }

    func send(_ request: NexusRequest, failure title: String, place: ActionPlace, finished: ((Bool) -> Void)? = nil) {
        Task {
            let succeeded = await perform(request, failure: title, place: place) != nil
            finished?(succeeded)
        }
    }

    // Returns the answer, or nil when the request failed. A port in use opens its sheet in the
    // window. The menu bar panel shows it from the next event. The settings and the first run
    // show the program that holds the port in an alert, because they have no sheet for it.
    @discardableResult
    func perform(_ request: NexusRequest, failure title: String, place: ActionPlace) async -> NexusResponse? {
        switch await outcome(of: request) {
        case .answer(let response):
            return response
        case .failure(let message):
            failure = ActionFailure(title: title, message: message, place: place)
            return nil
        case .portInUse(let conflict):
            switch place {
            case .window:
                sheet = .portInUse(service: conflict.service, holder: PortHolder(conflict))
            case .settings, .firstRun:
                failure = ActionFailure(title: title, message: conflict.description, place: place)
            case .menuBar, .background:
                break
            }
            return nil
        case nil:
            return nil
        }
    }

    // The outcome is nil without nexusd, for the sample data. A port in use is no answer,
    // because the start did not happen.
    func outcome(of request: NexusRequest) async -> RequestOutcome? {
        guard let client else {
            return nil
        }

        // A line for each request that cannot reach nexusd yet says nothing about a problem.
        if nexusdWaitsForAllow {
            return .failure("Nexus starts its background service after you click Allow… in the first run.")
        }

        if waitsForNewNexusd, !request.isSafeForAnOlderNexusd {
            ActivityTracker.log.write("request", "\(request.activitySummary) waits for the new nexusd")
            return .failure(waitsForNewNexusdText)
        }

        do {
            switch try await client.send(request) {
            case NexusResponse.unreadableRequest where waitsForNewNexusd:
                return .failure(waitsForNewNexusdText)
            case .failure(let message), .toolNotInstalled(let message):
                return .failure(message)
            case .portInUse(let conflict):
                return .portInUse(conflict)
            case let response:
                return .answer(response)
            }
        } catch {
            ActivityTracker.log.write("request", "\(request.activitySummary) did not reach nexusd: \(error)")
            return .failure(ErrorText.plain(error))
        }
    }

    private static let appVersion = NexusVersion.current()

    private var newNexusdText: String {
        let latest = versionCheck.restartDeadline.map { ", at the latest at \($0.clockTime)" } ?? ""
        return "Nexus starts version \(Self.appVersion) when its current work ends\(latest)."
    }

    var newNexusdBannerText: String {
        "\(newNexusdText) Until then you can start and stop services and workspaces, but you cannot make other changes."
    }

    private var waitsForNewNexusdText: String {
        "\(newNexusdText) Until then nexusd cannot take this change. Try again then, or click Restart Now on the Overview."
    }

    // An older nexusd sends no event while it waits for its work. A task that hangs sends none
    // either. So the deadline has a timer of its own.
    private func planRestartAtTheDeadline() {
        let deadline = isLive ? versionCheck.restartDeadline : nil

        guard deadline != deadlineRestart?.time else {
            return
        }

        deadlineRestart?.timer.cancel()
        deadlineRestart = deadline.map { time in (time, restartTimer(at: time)) }
    }

    // The check uses the planned time. So a change of the clock of the Mac during the sleep does
    // not skip the restart.
    private func restartTimer(at time: Date) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, time.timeIntervalSinceNow)))

            guard !Task.isCancelled else {
                return
            }

            self?.deadlineRestart = nil
            self?.restartOldNexusd(at: time)
        }
    }

    func restartForNewBuild(from place: ActionPlace) {
        guard versionCheck.beginRestart() else {
            return
        }

        runRestartForNewBuild(from: place)
    }

    // The next launch knows the restart only when launchctl did it.
    private func runRestartForNewBuild(from place: ActionPlace) {
        Task {
            guard await restartNexusd(from: place) else {
                versionCheck.restartFailed()
                return
            }

            UserDefaults.standard.set(Self.appIdentity, forKey: AppPreference.nexusdRestartBuild)
        }
    }

    // --waits-for-nexusd: a nexusd of an older build that starts the build of the app after its work.
    func showNexusdUpdateForCheck() {
        versionCheck.received(build: "0", updateBuild: Self.appIdentity)
    }

    // The answer and the event of nexusd can arrive in either order. After a success the switch
    // keeps the asked state until the next event, so it does not jump back for a moment. nexusd
    // sends no event when the list stays the same, for example after a start of a DNS server
    // that macOS does not use yet. The switch then shows the real state after a short wait. The
    // current state is the one of the last event.
    private func finishSwitch(_ key: String, succeeded: Bool, current: Bool?) {
        guard succeeded, current != switching[key] else {
            switching[key] = nil
            return
        }

        finishedSwitches.insert(key)

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.dropFinishedSwitch(key)
        }
    }

    private func dropFinishedSwitch(_ key: String) {
        guard finishedSwitches.remove(key) != nil else {
            return
        }

        switching[key] = nil
    }

    // A new user turns nexusd on with Allow… in the first run (plan.md, the order of the steps).
    // Until then, nexusd cannot answer, and a banner about it would only alarm. After the first run,
    // the app asks launchd no more. A check for .notRegistered alone let the requests through in the
    // VM test of 2026-11-30, so each state but .enabled counts.
    var nexusdWaitsForAllow: Bool {
        !AppPreference.isOn(AppPreference.firstRunDone)
            && SMAppService.agent(plistName: "\(NexusIdentifiers.daemon).plist").status != .enabled
    }

    private func watchNexusd() {
        let feed = NexusEventFeed()
        self.client = NexusClient()
        self.feed = feed

        Task { [weak self] in
            for await update in feed.updates {
                self?.apply(update)
            }
        }

        feed.start()
    }

    private func apply(_ update: NexusFeedUpdate) {
        switch update {
        case .event(.services(let list)):
            versionCheck.received(build: list.build, updateBuild: list.updateBuild)
            nexusdProblem = versionProblem
            restartOldNexusd()
            planRestartAtTheDeadline()
            installUpdatesThatWaited()
            let previous = services
            let versions = Set(services.map { "\($0.id) \($0.version)" })
            // The launch loads the installed packages already. So the first list only gets noted.
            let packagesChanged = announcedPackages != nil && list.installed != nil && list.installed != announcedPackages
            announcedPackages = list.installed
            services = list.services.compactMap(ServiceVersion.init).sorted(by: ServiceVersion.showsBefore)
            stoppedByStopAll = list.stoppedByStopAll
            settings.lanAccess = list.lanAccess ?? false
            settings.newInstanceAccount = list.newInstanceAccount ?? settings.newInstanceAccount
            receiveHerdPorts(list.herdPorts ?? [])
            notifyUnexpectedStops(from: previous)

            for id in finishedSwitches {
                switching[id] = nil
            }
            finishedSwitches = []
            startPendingServices()

            // The check at launch fails when nexusd does not answer yet. So an event of nexusd
            // checks again until one check works. Without a network that is at most once a
            // minute. Without the automatic check, only the installed packages load.
            if packagesChecked.isEmpty, AppPreference.isOn(AppPreference.checkPackageUpdates), lastPackageCheck.map({ Date.now.timeIntervalSince($0) > 60 }) ?? true {
                Task { await checkPackages() }
            } else if packagesChanged || installedProblem != nil || versions != Set(services.map { "\($0.id) \($0.version)" }) {
                // The command line can install, update or remove a package too. A restart of
                // nexusd can end the read of the installed packages.
                Task { await loadInstalledRuntimes() }
            }
        case .event(.sites(let list)):
            nexusdProblem = versionProblem
            notifyReadyWorkspaces(from: sitesSinceConnection ? siteList : nil, to: list)
            notifyRemovedWorkspaces(from: sitesSinceConnection ? siteList : nil, to: list)
            sitesSinceConnection = true
            siteList = list
            show(list)
            // A row that git removed shows "Removing" until this list no longer has its worktree. So
            // the row does not show its old state for a moment.
            removingWorktrees.formIntersection(list.sites.flatMap { $0.workspaces ?? [] }.map(\.worktree))
            notifyStoppedLinks(in: list)
        case .event(.tasks(let list)):
            show(list)
            restartOldNexusd()
        case .event(.dumpList(let list)):
            show(list)
        case .event(.dumpChanges(let change)):
            show(change)
        case .event(.restorePoints(let list)):
            restorePoints = list.points
            // nexusd sends the list at the start and after a change of the settings too.
            Task { await loadRestorePointSettings() }
        case .unreachable(let reason):
            sitesSinceConnection = false
            nexusdProblem = nexusdWaitsForAllow ? nil : .unreachable(reason)
            versionCheck.connectionEnded()
            planRestartAtTheDeadline()
            show(TaskList(tasks: []))
        case .unreadable(let reason):
            nexusdProblem = .otherVersion(reason)
        case .programChanged:
            // Only the nexus command records its file at its start. So the app never gets this.
            break
        }
    }

    private var versionProblem: NexusdProblem? {
        versionCheck.restartDidNotHelp ? .otherVersion("nexusd still has another version after a restart.") : nil
    }

    // A restart also ends the requests that nexusd still works on. The update check runs at each
    // launch, and it can start downloads at its end. So the restart waits for these too.
    func restartOldNexusd(at now: Date = .now) {
        guard isLive else {
            return
        }

        guard versionCheck.takeRestart(tasksRun: nexusdWorks, at: now) else {
            registerNexusdWithLowPriorityAgain()
            return
        }

        runRestartForNewBuild(from: .window)
    }

    private var nexusdWorks: Bool {
        !tasks.isEmpty || checkingPackages || !startingDownloads.isEmpty
    }

    // Nexus up to 1.5.9 registered nexusd with a low CPU priority (issue #25). A new registration
    // stops and starts nexusd with its services. So it waits for the new nexusd and the end of its
    // tasks, and it runs one time for each build of the app, also over more launches of the app.
    private func registerNexusdWithLowPriorityAgain() {
        guard isLive, !nexusdPriorityChecked, versionCheck.nexusdHasAppBuild, !nexusdWorks else {
            return
        }

        nexusdPriorityChecked = true

        guard UserDefaults.standard.string(forKey: AppPreference.nexusdRegistrationBuild) != Self.appIdentity else {
            return
        }

        Task {
            guard await LaunchdJob.hasLowPriority(label: NexusIdentifiers.daemon) else {
                return
            }

            guard versionCheck.nexusdHasAppBuild, !nexusdWorks else {
                nexusdPriorityChecked = false
                return
            }

            UserDefaults.standard.set(Self.appIdentity, forKey: AppPreference.nexusdRegistrationBuild)
            ActivityTracker.log.write("background", "Nexus registers nexusd again, because macOS runs it with a low priority")

            do {
                try await BackgroundServiceRegistration.daemon().registerAgain()
            } catch {
                failure = ActionFailure(title: "Nexus did not start its background service again", message: ErrorText.plain(error), place: .window)
            }
        }
    }

    // Groups first, then the sites outside a group, then the folders of projects (D58). nexusd
    // keeps the new order.
    func sortByName() {
        guard isLive else {
            sortSampleByName()
            return
        }

        let byName: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
        let groups = siteLayout.compactMap { entry -> SiteLayoutEntry? in
            guard case .group(let name, let hosts) = entry else {
                return nil
            }

            return .group(name: name, hosts: hosts.sorted(by: byName))
        }
        let sites = siteLayout.compactMap { entry -> String? in
            guard case .site(let host) = entry else {
                return nil
            }

            return host
        }

        let sorted = groups.sorted { byName($0.groupName ?? "", $1.groupName ?? "") } + sites.sorted(by: byName).map(SiteLayoutEntry.site)
        changeLayout(sorted, failure: "Nexus did not sort the sites")
    }

    private func sortSampleByName() {
        let sorted = siteEntries.map { entry -> SiteEntry in
            switch entry {
            case .site:
                return entry
            case .group(var group):
                group.sites.sort { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
                return .group(group)
            case .parked(var folder):
                folder.sites.sort { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
                return .parked(folder)
            }
        }

        siteEntries = sorted.sorted { first, second in
            if first.sortRank != second.sortRank {
                return first.sortRank < second.sortRank
            }

            return first.sortName.localizedStandardCompare(second.sortName) == .orderedAscending
        }
    }

    func filteredEntries() -> [SiteEntry] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()

        guard !query.isEmpty else {
            return siteEntries
        }

        return siteEntries.compactMap { entry in
            let matches = entry.sites.filter { $0.host.lowercased().contains(query) }

            switch entry {
            case .site:
                return matches.isEmpty ? nil : entry
            case .group(var group):
                group.sites = matches
                return matches.isEmpty ? nil : .group(group)
            case .parked(var folder):
                folder.sites = matches
                return matches.isEmpty ? nil : .parked(folder)
            }
        }
    }
}
