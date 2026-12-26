import Darwin
import Foundation
import NexusConfig
import NexusCore
import NexusDNS
import NexusDumps
import NexusIPC
import NexusLaravel
import NexusMail
import NexusRuntime
import NexusSupervisor
import NexusTLS

public protocol ManifestSource: Sendable {
    func manifest(from url: URL) async throws -> Manifest
}

public struct HTTPManifestSource: ManifestSource {
    private let keys: [String]

    public init(keys: [String] = SignedManifest.ownerKeys) {
        self.keys = keys
    }

    // A failure on the side of GitHub gets one more try through its API (GitHubReleaseAsset). Only
    // a manifest with a valid signature of the owner counts (group 8).
    public func manifest(from url: URL) async throws -> Manifest {
        let (data, status) = try await Self.data(for: URLRequest(url: url))

        if (200..<300).contains(status) {
            return try Manifest.decode(from: SignedManifest.verifiedBytes(of: data, keys: keys))
        }

        guard GitHubReleaseAsset.isTemporaryFailure(status), let request = try? await GitHubReleaseAsset.apiRequest(for: url) else {
            throw RuntimeError.httpStatus(status, url)
        }

        let (apiData, apiStatus) = try await Self.data(for: request)

        guard (200..<300).contains(apiStatus) else {
            throw RuntimeError.httpStatus(status, url)
        }

        return try Manifest.decode(from: SignedManifest.verifiedBytes(of: apiData, keys: keys))
    }

    // A connection that stopped gets one more try (DownloadRetry).
    private static func data(for request: URLRequest) async throws -> (Data, Int) {
        do {
            return try await dataOnce(for: request)
        } catch let error where DownloadRetry.isBrokenConnection(error) {
            return try await dataOnce(for: request)
        }
    }

    private static func dataOnce(for request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 200)
    }
}

// The work of nexusd: it answers each request from the app or the CLI. It has no XPC code, so
// tests call it directly. The helper and the root CA have no default, so a test can never
// change /etc or the login keychain by accident.
public actor NexusEngine {
    public static let dnsServiceID = NexusServiceID.dns

    let paths: NexusPaths
    let supervisor: ProcessSupervisor
    let processSupervisor: ProcessSupervisor
    let installer: RuntimeInstaller
    let catalog: ServiceCatalog
    let stateStore: EngineStateStore
    private let manifestSource: any ManifestSource
    let helper: any PrivilegedHelper
    let certificateAuthority: CertificateAuthority
    private let systemFiles: SystemDNSFiles
    private let unregister: @Sendable () -> Void
    // Starts or stops the crash reports of nexusd after a change of the setting in the app. The
    // answer of the request comes after the change.
    private let applyCrashReports: @Sendable (Bool) async -> Void
    private let helperRetryDelay: Duration

    private var dnsServer: DNSServer?
    private var dnsState: ServiceState = .stopped
    var systemFilesProblem: String?
    var writtenHosts: [String]?
    private var systemFilesQueue = SerialQueue()
    // The new dev TLD while setTLD runs. Its resolver file exists before the state names it, so
    // a write of the system files in that time must not remove it.
    private var tldInChange: String?
    private var helperRetry: Task<Void, Never>?
    private(set) var uninstalling = false
    private var webQueue = SerialQueue()
    private var watchers: [UUID: AsyncStream<NexusEvent>.Continuation] = [:]
    private(set) var publishedServices: ServiceList?
    private var publishedSites: SiteList?
    // The site list reads the parked folders and the runtimes on disk. So nexusd makes it again
    // only after a request that changes something, a change in a parked folder or a new watcher,
    // and not after each change of a process.
    private var sitesMayHaveChanged = true
    private var publishing = false
    private var publishAgain = false
    private var observesSupervisor = false
    let activity: ActivityLog?
    private var loggedStates: [String: String] = [:]
    private let build = NexusVersion.identity()
    // The last start of each service that failed on a port in use (D31).
    var portConflicts: [String: PortConflict] = [:]
    // The extensions and modules of each runtime, with the modification dates of their folders.
    // The service list needs them after each change of a service.
    var toggleNameCache: [String: (stamp: [String], names: Set<String>)] = [:]
    // The Node hint of each site folder, with the modification dates of its version files. The
    // site list needs the hints after each change.
    var nodeHintCache: [String: (stamp: [Double], hint: NodeVersionHint?)] = [:]
    // The watch of the parked folders, and the sites of the last configuration that nginx and
    // Apache accepted (D62).
    var parkedWatcher: FolderWatcher?
    var appliedSites: [String]?
    var automaticWebFailure: String?
    // The web services that the user stopped with nexus stop. This holds until nexusd stops, so
    // a new start of nexusd starts them for the sites.
    var servicesStoppedByHand: Set<String> = []
    // The watch of the .git folders of the sites (D40).
    var worktreeWatcher: FolderWatcher?
    var watchedRepositories: Set<String> = []
    var watchedPlainFolders: Set<String> = []
    var worktreeSignature: [String] = []
    var reconcilingWorkspaces = false
    var reconcileAgain = false
    var watchingStopped = false
    var settingUpWorkspaces = false
    var setupAgain = false
    // Each setup that runs now, with its worktree as the key (issue #24). The commands of a setup
    // can call wp and composer through the links in bin/. nexusd must not refuse them (Phase 4, 3e).
    // A removal stops the setup of its worktree before git deletes it (issue #12).
    var runningSetups: [String: RunningSetup] = [:]
    // The setups after their start that wait for a place for their rest, in the order of their start.
    var waitingSetups: [StartedSetup] = []
    // The worktrees of the setups whose result is not stored yet. No new setup starts for them.
    var endingSetups: Set<String> = []
    // nexusd could not store the result of a setup. No new setup starts until the next trigger.
    var setupsHalted = false
    // The setups in their rest, and each setup from its start to the end of its last step.
    var setupRests = 0
    var openSetups = 0
    // The most setups that run their rest at the same time.
    let setupLimit: Int
    // A stop can end a command of a setup halfway, for example a migration. The next setup then runs
    // that command again. This counts the setups that run their commands now.
    var workspaceCommandRuns = 0
    // One choice of ports or Redis indexes at a time, from its read of the state to its write.
    var numberQueue = SerialQueue()
    // One clone of the data folder of an instance at a time. The freeze of an instance changes four
    // of its settings and puts them back. A second freeze in that time would keep the wrong ones.
    var instanceCloneQueues: [String: SerialQueue] = [:]
    // The spare clones of each instance, from the freeze of an earlier start (issue #24).
    var spareClones: [String: [SpareClone]] = [:]
    // When Nexus added each new workspace, with the key of its site. A freeze reads it (issue #24).
    var addedWorkspaces: [String: [AddedWorkspace]] = [:]
    // The clones of vendor/ and node_modules/ of all workspaces, one at a time (issue #25).
    let installFolderQueue = InstallFolderQueue()
    // The time of each step of the start of a setup, with the owner of the workspace as the key.
    var setupStepTimes: [String: [SetupStepTime]] = [:]
    // A setup runs an install of Yarn now. Two of these installs at the same time break the cache
    // that they share.
    var yarnInstallRuns = false
    // The change of the links in the posts of a WordPress workspace after Ready, with its progress
    // from 0 to 1. The key is the owner of the processes of that workspace (Phase 4, 3e).
    var linkChanges: [String: Task<Void, Never>] = [:]
    var linkProgress: [String: Double] = [:]
    // The load of the dump file into a new workspace, with the same key.
    var dumpProgress: [String: WorkspaceDumpProgress] = [:]
    // The check of the dump file of a WordPress site, with the host as the key.
    var dumpChecks: [String: Task<WordPressDumpCheck, Error>] = [:]
    var dumpCheckProgress: [String: WorkspaceDumpProgress] = [:]
    var dumpCheckFailures: [String: String] = [:]
    // The tables of a dump file for the sheet "Import a database", with the file, its size and its
    // date as the key. One entry for each file.
    var dumpTableReads: [String: Task<[String]?, Error>] = [:]
    // The program that a setup runs now in each worktree: an install or a command of the site.
    var runningCommands: [String: Task<CommandOutput, Error>] = [:]
    // The background processes that nexusd started, the run of the sync that changes them, and what
    // stops one of them. An entry in processProblems has the owner of the process as its key.
    var runningProcesses: [String: BackgroundProcess] = [:]
    var processSync: Task<Void, Never>?
    var processSyncAgain = false
    var stoppingAllServices = false
    var observesProcesses = false
    var plannedProcessProblems: [String: [String]] = [:]
    var processProblems: [String: [String]] = [:]
    var mainProcessPlans: [String: MainProcessPlan] = [:]
    var mainProbeFailures: [String: MainProbeFailure] = [:]
    // The state of each Node.js app by its process id, so a crash or a restart reaches the app.
    var appStates: [String: ServiceState] = [:]
    // The dev servers and Node.js apps that run on demand (owner, 2026-11-15). The key of each map is
    // the owner of the processes. nexusd keeps these in memory. After its start nothing runs until a
    // page opens. A sync fills the planned maps and then replaces the other two. So a check during a
    // sync reads complete maps.
    var accessLogWatch: AccessLogWatch?
    var accessLogHosts: [String: String] = [:]
    var lastPageRequest: [String: Date] = [:]
    // The last idle check that found an open tab of the owner. An open tab is no page. So it does
    // not change lastPageRequest.
    var lastOpenTab: [String: Date] = [:]
    var startedOnDemand: Set<String> = []
    var devServerPlans: [String: DevServerPlan] = [:]
    var plannedDevServers: [String: DevServerPlan] = [:]
    var devServerFailures: [String: DevServerFailure] = [:]
    var runningDevServers: Set<String> = []
    var onDemandPrograms: [String: OnDemandPrograms] = [:]
    var plannedOnDemandPrograms: [String: OnDemandPrograms] = [:]
    var mainDevServerPlans: [String: MainProcessPlan] = [:]
    // The pages of the last write, by their host. Each sync and each page asks for a write. So the
    // files change only when a page changes (owner, 2026-11-15).
    var writtenDevServerPages: [String: String]?
    var devServerCheck: Task<Void, Never>?
    var corepackInstall: Task<Void, Never>?
    var corepackRun: Task<Void, any Error>?
    // The PHP limits of each Composer project, by its folder, with the modification dates of
    // composer.json and composer.lock.
    var composerPHPs: [String: (stamp: String, value: ComposerPHP?)] = [:]
    var corepackFailure: (nextTry: ContinuousClock.Instant, reason: String)?
    var restartFailedProcesses = false
    var processesWaitForAService = false
    var worktreeWatchers: [String: FolderWatcher] = [:]
    var databaseRemovalRun: Task<Void, Never>?
    var databaseRemovalsAgain = false
    var databaseRemovalRetry: Task<Void, Never>?
    var trashCheck: Task<Void, Never>?
    var trashCheckWait: Duration = .seconds(86_400)
    // The restore points on the disk, by their id. The writes make the file of a large database from
    // its clone. The queues hold the work of each database.
    var restorePoints: [String: RestorePointRecord] = [:]
    var restorePointWrites: [String: Task<Void, Never>] = [:]
    var restorePointQueues: [String: SerialQueue] = [:]
    // The saves and the ways back that run now. Another journal on the disk is of work that stopped.
    var runningJournals: Set<String> = []
    // The interrupted swaps whose server started normally again.
    var cleanStarts: Set<String> = []
    var restorePointCheck: Task<Void, Never>?
    var restorePointCheckWait: Duration = .seconds(3600)
    var restorePointStore: RestorePointStore { RestorePointStore(root: paths.restorePoints) }
    var freeDiskSpace: @Sendable (URL) -> Int64 = NexusEngine.volumeSpace
    // The idle stop of workspaces (owner, 2026-11-15). The key of each map is the owner of the
    // processes of a workspace. activityTimes holds the last command or request, and lastStarts the
    // last start. Both are in memory only. activityBaseline is the start of this nexusd, so a
    // workspace that ran at that moment gets the whole idle time. workspaceStarts holds each start
    // until the servers of that workspace take connections. heldServers is the list that the gate got
    // last. After the first page, stoppedOwners holds each owner of a stopped workspace. The stop adds
    // an owner and the start removes it. An extra owner costs only a read of the state.
    var activityTimes: [String: Date] = [:]
    var lastStarts: [String: Date] = [:]
    var activityBaseline = Date.now
    var workspaceStarts: [String: WorkspaceStart] = [:]
    var stoppedOwners: Set<String> = []
    var knowsStoppedOwners = false
    // The worktrees whose configuration nexusd could not read at the last check (issue #13).
    var unreadableConfigurations: Set<String> = []
    var idleCheck: Task<Void, Never>?
    var idleCheckWait: Duration = .seconds(60)
    // The removal of merged workspaces (issue #23). mergeResults holds the answer of git for each
    // pair of a branch commit and the commits of the main branch. A merge check takes about 0.4
    // seconds in a large repository. So the next check asks git only after one of the commits changed.
    var mergedCheck: Task<Void, Never>?
    var mergedCheckWait: Duration = .seconds(MergedWorkspaces.checkEvery)
    var checkingMergedWorkspaces = false
    var mergeResults: [String: Bool] = [:]
    // The ports of Nexus that a running Herd also listens on. The check each minute updates them.
    var herdPorts: [Int] = []
    // The database connections of each Laravel project of Herd, with the digest of the files that
    // the probe reads. nil connections: the configuration did not load.
    var herdConnections: [String: (files: String, connections: [LocalDatabaseConnection]?)] = [:]
    var heldServers: Set<GatedServer> = []
    let serverGate: any WorkspaceServerGate
    // The number of the hand-over of each server program that started through the gate, with its id
    // as the key (plan item 3e). The number comes after the start in the supervisor. So each state
    // of that program in the supervisor belongs to that start.
    var serverHandOvers: [String: Int] = [:]
    // The public links (group 4, 4b). shareStarts holds the start that runs for each target host.
    // stoppedStarts holds a stop that came before the record of such a start. sharePrograms holds the
    // program of each link by its share id. notReadySince holds the first check of each link without a
    // connection. wakeChecks holds the links that the check after a wake reads now. linkPageTimes
    // holds the last page of each owner that a link gave, for the last activity. A line of a visitor
    // log from before launched is from an earlier start of nexusd. launched never changes, while
    // activityBaseline moves to the start of the idle checks and a test can change it.
    nonisolated let launched = Date.now
    var shareStarts: [String: Task<ShareInfo, any Error>] = [:]
    var stoppedStarts: [String: ShareEndReason] = [:]
    var sharePrograms: [String: ShareProgram] = [:]
    var shareVisits: [String: ShareVisits] = [:]
    var notReadySince: [String: Date] = [:]
    var wakeChecks: Set<String> = []
    var endingShares: Set<String> = []
    var linkPageTimes: [String: Date] = [:]
    var shareLogWatch: ShareLogWatch?
    var shareCheck: Task<Void, Never>?
    var lastConnectionCheck = Date.distantPast
    var powerWatch: SystemPowerWatch?
    // The own domain (group 4, 4h). ownDomainSetup holds a setup that runs or that failed.
    // ownDomainTunnel is the cloudflared of the own-domain links. ownDomainQueue runs one change at
    // Cloudflare or of the tunnel at a time. ownDomainRulesChanged is true while a job for new rules
    // waits in that queue. ownDomainGeneration counts the programs of the tunnel.
    // ownDomainDisconnects counts the Disconnect calls that run. ownDomainLeaving stays true until
    // the last one ends, so no own-domain link starts while a second call waits for its turn.
    // cloudflareKeys has no real default, so a test never changes the login keychain by accident.
    var ownDomainSetup: OwnDomainSetup?
    var ownDomainTunnel: OwnDomainTunnel?
    var ownDomainQueue = SerialQueue()
    var ownDomainRulesChanged = false
    var ownDomainGeneration = 0
    var ownDomainDisconnects = 0
    var ownDomainLeaving: Bool { ownDomainDisconnects > 0 }
    var ownDomainSeams = OwnDomainSeams.live
    var cloudflareKeys: any CloudflareKeyStore
    // Vite Live and Build of the links (group 4, 4e). buildShareOwners holds each owner whose link
    // uses Build. wantedProcesses makes it from the state. shareBuilds holds the build that runs for
    // each share id. shareHotWatchers watches the public folder of each Live link. writtenHotTexts
    // holds the text of public/hot in the last share block. madeBuildOutput holds the share ids whose
    // build made the output folder. viteAppFolders holds the folder of each Node.js app by its host,
    // from the last configuration of nginx.
    var buildShareOwners: Set<String> = []
    var shareBuilds: [String: Task<Void, any Error>] = [:]
    var shareHotWatchers: [String: FolderWatcher] = [:]
    var writtenHotTexts: [String: String] = [:]
    var madeBuildOutput: Set<String> = []
    var viteAppFolders: [String: URL] = [:]
    // The list of the requests of the links (group 4, 4f). linkRequestDetails holds the detail of each
    // request by the share id. linkListHosts holds the local hosts of the active links with the list
    // on. The app counts the requests of a link in its dump list.
    var linkRequestDetails: [String: LinkRequestDetails] = [:]
    var linkRequestLogWatch: ShareLogWatch?
    var linkListHosts: [String] = []
    // A client that waits for a server when nexusd stops gets this reason (plan item 3e).
    static let gateEndText = "nexusd stops now. Connect again in a few seconds."
    // The problem of each server of a removed workspace, with its folder as the key.
    var databaseRemovalProblems: [String: DatabaseRemovalProblem] = [:]
    // The folders of the clones that a setup makes now, and of the servers that a removal stops.
    var cloningServers: Set<String> = []
    // The MongoDB instances with a lock for a clone, also a lock that comes late.
    var lockingMongoDBInstances: Set<String> = []
    var removingServers: Set<String> = []
    var knownHosts: Set<String>?
    var configurationWatcher: FolderWatcher?
    var watchedConfigurations: Set<String> = []
    // The folders with the network settings of the WordPress sites (Phase 4, 3g).
    var wordPressWatcher: FolderWatcher?
    var watchedWordPressFolders: Set<String> = []
    var removingWorktrees: Set<String> = []
    // The worktrees that a removal of Nexus removes now. The watch of git leaves them to that
    // removal, because it deletes what git leaves after it stops (issue #12).
    var removalsByNexus: Set<String> = []
    var checkingWorktrees: Set<String> = []
    var recheckWorktrees: Set<String> = []
    var worktreeRemovalCheck: @Sendable (String) async -> Bool = { await NexusEngine.gitRemoves($0) }
    // A test gives its own answer. nil keeps each program, because nexusd does not know the tabs.
    var openConnectionPorts: @Sendable (Set<Int>) async -> Set<Int>? = { await PortInspector.portsWithOpenConnections($0) }
    // A test gives its own answer for the port of a public/hot. So it needs no listener in the ports
    // of Nexus.
    var hotFilePortAnswers: @Sendable (Int) -> Bool = { PortInspector.acceptsLoopbackConnections($0) }
    // A test gives its own answers and short times for the links (group 4, 4b).
    var shareChecks = ShareChecks.live
    var shareBlockAnswers: @Sendable (Int) -> Bool = { PortInspector.acceptsConnections($0) }
    var shareCheckInterval: Duration = .seconds(15)
    var shareWakeLimit: TimeInterval = 90
    var shareConnectionLimit: TimeInterval = 300
    var shareWaits = ShareWaits.standard
    // The plan of 4c for each link by its share id (group 4, 4c).
    var shareHostPlans: [String: ShareHostPlan] = [:]
    // A test gives its own answer for the redirect of a site (F1). So it needs no nginx.
    var shareRedirectProbe: @Sendable (String, Int) async -> String? = { await NexusEngine.redirectProbe(host: $0, httpsPort: $1) }
    // A test gives its own build and a short time limit (group 4, 4e).
    var shareBuildCommand: @Sendable (String) -> String = { DevServer.buildCommand(for: $0) }
    var shareBuildTimeLimit: Duration = .seconds(600)
    // The Redis indexes that nexusd empties now.
    var emptyingRedisIndexes: Set<WorkspaceRedisIndex> = []
    // The first check of the worktrees looked for workspaces that got no Redis index (issue #23).
    var checkedWorkspacesWithoutRedisIndex = false
    // The downloads and database copies that run now, and the last task list of the watchers.
    private(set) var runningTasks: [String: RunningTask] = [:]
    // What a new site that failed left behind, by the id of its task (3i). "Move to trash" removes
    // only these. The folders that a new site makes now, so a second one with that name waits.
    var siteLeftovers: [String: SiteLeftovers] = [:]
    var creatingSites: Set<String> = []
    var lastBackupRead: BackupRead?
    // Two new Laravel sites share one install of laravel/installer.
    var laravelInstallerInstall: Task<Void, Error>?
    // The last manifest that nexusd read, with the time of the read. The check of cloudflared
    // before a link uses it for one hour. Each link that starts during an install of cloudflared
    // waits for that install (group 4, 4a).
    var lastManifest: (read: Date, manifest: Manifest)?
    var cloudflaredInstall: Task<Void, Error>?
    // Two MongoDB installs at the same time share one install of the MongoDB tools.
    var mongoDBToolsInstall: Task<Void, Error>?
    // The databases that a copy writes now, as "<instance> <name>". nexusd refuses a second copy
    // into one of them. It also refuses a second install of a package that it installs now. And
    // it refuses a copy into an instance that an update stops now.
    var copyTargets: Set<String> = []
    // An import, an export or the work of a restore point that uses a server now. A workspace does not
    // stop during it.
    var databaseWork: [UUID: DatabaseTarget] = [:]
    var installTargets: Set<String> = []
    // The project folders of the worktrees that createWorktree adds now. The check of the
    // worktrees gives them no workspace, so the request makes it with the databases of its choice.
    var worktreesInCreation: Set<String> = []
    var updatingServices: Set<String> = []
    // The configuration of each main checkout, with the files that it came from. The Site screen
    // and the start of a new workspace read it. The file of these answers loads at the first read,
    // and each new answer goes to that file in the order of the answers (issue #25).
    var shownConfigurations: [String: ShownConfiguration] = [:]
    var readsShownConfigurationFile = true
    var shownConfigurationSaves = SerialQueue()
    // The requests that nexusd works on now, the watch of the build of the app on disk, the new
    // build that nexusd starts after its work, and whether nexusd stops now for an update.
    var openRequests = 0
    var updateCheck: UpdateCheck?
    var updateWatch: Task<Void, Never>?
    var updateBuild: String?
    // The end of the hold of the setups when a new build is gone again (issue #13).
    var updateWaitEnd: Task<Void, Never>?
    var stoppingForUpdate = false
    private var publishedTasks: TaskList?
    private var tasksTicker: Task<Void, Never>?
    // The SMTP receiver of nexusd and the port conflict of its last start, the route of each mail
    // to Mailpit or to the outbox, and the process of Mailpit that got the waiting mails last.
    var mailReceiver: SMTPReceiver?
    var mailReceiverConflict: PortConflict?
    let mailRouter: MailRouter
    var mailpitWithWaitingMails: Int32?
    // A mail can reach the outbox while Mailpit runs, for example from a queue worker that still
    // has an old port. So nexusd tries the outbox again while Mailpit runs.
    var mailRetry: Task<Void, Never>?
    var mailRetryInterval: Duration = .seconds(15)
    // The PHP library of the dump viewer in the app, and its copy in php/dumps that the stubs name.
    // A copy that failed is not tried again until nexusd starts again.
    let dumpLibrarySource: URL?
    var installedDumpLibrary: URL?
    var dumpLibraryFailed = false
    // The PHP versions whose configuration nexusd wrote during its start. nil after the start.
    var phpLinesWrittenAtStart: Set<String>?
    // The sites and the workspaces by host and by folder. The mail receiver and the dump store read
    // the map on their own threads. A burst of changes of the sites builds it once more after the
    // build that runs.
    let siteMap: SharedSiteMap
    private var siteMapMayHaveChanged = false
    private var siteMapBuild: Task<Void, Never>?
    // The receiver and the store of the caught dumps, and the problem of the last start of the
    // receiver. The reader threads of the receiver raise dumpSignal. The ticker then sends the
    // changes of the store.
    var dumpReceiver: DumpReceiver?
    var dumpReceiverProblem: String?
    let dumpStore: DumpStore
    let dumpSignal = DumpChangeSignal()
    var dumpTicker: Task<Void, Never>?
    // The blocked events of PHP by host, reason and kind of request, and the parts of the last dump
    // list that all watchers got.
    var dumpEventBlocks: [EventDumpBlockKey: EventDumpBlock] = [:]
    var publishedDumpHead: DumpState?
    // The web page of the dumps and the problem of its last start. nexusd serves it. A test asks
    // for it, so the other tests do not take its port.
    let servesDumpPage: Bool
    var dumpPageServer: DumpPageServer?
    var dumpPageProblem: String?
    // The indices of the log files that the web page of the logs reads (group 7).
    let logPageStore = LogPageStore()
    // The setup of a workspace waits until vendor and node_modules have no change for this time.
    let workspaceFolderQuiet: Duration
    // The app saves each section of the Site screen by itself. So edits come in a row, and one
    // setup after the last edit is enough.
    let siteEditSettle: Duration
    // The check of a port that the engine chooses for a workspace, an app, a link or a service.
    // Tests run many engines in one process at the same time, and two engines must not choose the
    // same port before one of them listens on it. So the tests give a check that also claims the port.
    let portIsFree: @Sendable (Int) -> Bool

    public init(
        paths: NexusPaths,
        helper: any PrivilegedHelper,
        certificateAuthority: CertificateAuthority,
        supervisor: ProcessSupervisor = ProcessSupervisor(),
        processSupervisor: ProcessSupervisor = ProcessSupervisor(),
        downloader: any PackageDownloader = URLSessionDownloader(),
        manifestSource: any ManifestSource = HTTPManifestSource(),
        systemFiles: SystemDNSFiles = SystemDNSFiles(),
        helperRetryDelay: Duration = .seconds(5),
        workspaceFolderQuiet: Duration = .seconds(6),
        siteEditSettle: Duration = .seconds(2),
        setupLimit: Int = 3,
        serverGate: any WorkspaceServerGate = NoServerGate(),
        dumpLibrarySource: URL? = nil,
        servesDumpPage: Bool = false,
        activity: ActivityLog? = nil,
        cloudflareKeys: any CloudflareKeyStore = NoCloudflareKeyStore(),
        unregister: @escaping @Sendable () -> Void = {},
        applyCrashReports: @escaping @Sendable (Bool) async -> Void = { _ in },
        portIsFree: @escaping @Sendable (Int) -> Bool = PortInspector.isFree
    ) {
        self.paths = paths
        self.portIsFree = portIsFree
        self.cloudflareKeys = cloudflareKeys
        self.servesDumpPage = servesDumpPage
        self.applyCrashReports = applyCrashReports
        self.activity = activity
        self.supervisor = supervisor
        self.processSupervisor = processSupervisor
        self.installer = RuntimeInstaller(paths: paths, downloader: downloader)
        self.catalog = ServiceCatalog(paths: paths)
        let siteMap = SharedSiteMap()
        self.siteMap = siteMap
        self.mailRouter = MailRouter(outbox: MailOutbox(folder: paths.mailOutbox), sites: siteMap)
        self.dumpStore = DumpStore(file: paths.dumpLog) { request in siteMap.current.location(of: request) }
        self.stateStore = EngineStateStore(paths: paths)
        self.manifestSource = manifestSource
        self.helper = helper
        self.certificateAuthority = certificateAuthority
        self.systemFiles = systemFiles
        self.helperRetryDelay = helperRetryDelay
        self.workspaceFolderQuiet = workspaceFolderQuiet
        self.siteEditSettle = siteEditSettle
        self.setupLimit = max(1, setupLimit)
        self.serverGate = serverGate
        self.dumpLibrarySource = dumpLibrarySource
        self.unregister = unregister
    }

    public func handle(_ request: NexusRequest) async -> NexusResponse {
        let origin = Self.origin(of: request)
        let agent: String? = if case .fromAgent(let name, _) = request { name } else { nil }
        let request = request.inner

        guard !stoppingForUpdate else {
            return .failure(message: "nexusd starts again for an update of Nexus. Try again in a few seconds.")
        }

        openRequests += 1

        defer {
            openRequests -= 1

            if request.mayChangeSites {
                sitesChanged()
            }
        }

        // A request that names a workspace counts as activity (owner, 2026-11-15).
        if let named = request.namedWorkspace ?? workspaceOfRestorePoint(in: request) {
            await noteActivity(host: named.host, workspace: named.name)
        }

        do {
            switch request {
            case .status:
                return .services(try await serviceStatus())
            case .start(let id):
                return .done(message: try await serialWeb { try await self.start(id) })
            case .stop(let id):
                return .done(message: try await serialWeb { try await self.stop(id, cause: "request stop from \(origin)") })
            case .restart(let id):
                return .done(message: try await serialWeb { try await self.restart(id, cause: "request restart from \(origin)") })
            case .stopAll:
                return .done(message: try await serialWeb { try await self.stopAll(cause: "request Stop all services from \(origin)") })
            case .startStopped:
                return .done(message: try await serialWeb { try await self.startStopped() })
            case .setPort(let id, let port):
                return .done(message: try await serialWeb { try await self.setPort(id, port) })
            case .setWebPorts(let http, let https):
                return .done(message: try await serialWeb { try await self.setWebPorts(http: http, https: https) })
            case .available:
                return .available(try await manifest().packages)
            case .installed:
                return .installed(await installer.installedRuntimes())
            case .install(let name, let line):
                return .done(message: try await install(name: name, line: line))
            case .remove(let name, let line):
                return .done(message: try await remove(name: name, line: line))
            case .trust:
                return .done(message: try await trust())
            case .rootCertificate:
                return .rootCertificate(rootCertificateInfo())
            case .certificate(let hosts):
                return .done(message: try certificate(for: hosts))
            case .hosts:
                return .hosts(await stateStore.current().hosts.sorted())
            case .addHost(let host):
                return .done(message: try await addHost(host))
            case .removeHost(let host):
                return .done(message: try await removeHost(host))
            case .uninstall:
                return .done(message: try await uninstall())
            case .crashReports(let enabled):
                await applyCrashReports(enabled)
                return .done(message: enabled ? "nexusd sends crash reports." : "nexusd sends no crash reports.")
            case .sites:
                return .sites(await siteInfo())
            case .addSite(let folder, let host, let aliases, let php, let server, let group, let runsAs, let command, let address, let node, let workspaceDatabases):
                let settings = SiteChange(node: node, runsAs: runsAs, command: command, address: address, workspaceDatabases: WorkspaceDatabaseChoice(workspaceDatabases))
                return .done(message: try await serialWeb { try await self.addSite(folder: folder, host: host, aliases: aliases, php: php, server: server, group: group, settings: settings) })
            case .createSite(let site):
                // A new site runs for minutes, so it does not wait in the queue of the changes.
                return .siteCreated(try await createSite(site))
            case .removeSiteLeftovers(let id):
                return .done(message: try await removeSiteLeftovers(id: id))
            case .inspectBackup(let path, let password):
                return .backup(try await inspectBackup(path: path, password: password))
            case .importSite(let site):
                return .siteCreated(try await importSite(site))
            case .removeSite(let host):
                return .done(message: try await serialWeb { try await self.removeSite(host) })
            case .editSite(let host, let change):
                return .done(message: try await serialWeb { try await self.editSite(host, change: change) })
            case .restartApp(let host, let workspace):
                return .done(message: try await restartApp(host: host, workspace: workspace))
            case .park(let folder, let php, let server):
                return .done(message: try await serialWeb { try await self.park(folder: folder, php: php, server: server) })
            case .unpark(let folder):
                return .done(message: try await serialWeb { try await self.unpark(folder: folder) })
            case .setSiteLayout(let layout):
                return .done(message: try await serialWeb { try await self.setSiteLayout(layout) })
            case .siteDefaults:
                return .siteDefaults(await stateStore.current().siteDefaults)
            case .setSiteDefaults(let defaults):
                return .done(message: try await setSiteDefaults(defaults))
            case .setDevServerStop(let stop):
                return .done(message: try await setDevServerStop(stop))
            case .extensions(let php):
                return .toggles(try await extensionToggles(line: php))
            case .setExtension(let php, let name, let enabled):
                return .done(message: try await serialWeb { try await self.setExtension(line: php, name: name, enabled: enabled) })
            case .modules(let server):
                return .toggles(try await moduleToggles(server))
            case .setModule(let server, let name, let enabled):
                return .done(message: try await serialWeb { try await self.setModule(server, name: name, enabled: enabled) })
            case .customSettings(let php):
                return .lines(try await customSettings(line: php))
            case .setCustomSettings(let php, let lines):
                return .done(message: try await serialWeb { try await self.setCustomSettings(line: php, lines: lines) })
            case .siteLines(let host):
                return .lines(try await siteLines(host: host))
            case .setSiteLines(let host, let lines):
                return .done(message: try await serialWeb { try await self.setSiteLines(host: host, lines: lines) })
            case .lan(let enabled):
                return .done(message: try await serialWeb { try await self.lan(enabled) })
            case .tld(nil):
                return .done(message: "The dev TLD is .\(await stateStore.current().tld).")
            case .tld(let tld?):
                return .done(message: try await serialWeb { try await self.setTLD(tld) })
            case .databases:
                return .databases(try await databaseInstances())
            case .databaseSizes(let instance):
                return .databaseSizes(try await databaseSizes(instance))
            case .setAccount(let instance, let account):
                return .done(message: try await serialWeb { try await self.setAccount(instance, account) })
            case .setNewInstanceAccount(let account):
                return .done(message: try await setNewInstanceAccount(account))
            case .copyDatabase(let copy):
                // A copy can take minutes, so it does not wait in the queue of the changes.
                return try await copyDatabase(copy).response
            case .sourceDatabases(let source, let instance):
                return .databaseSizes(try await sourceDatabases(source, instance: instance))
            case .stopTask(let id):
                return .done(message: stopTask(id))
            case .tool(let tool, let folder, let argumentFolder, let debug, let activity, let server):
                return .tool(try await toolRequest(tool, folder: folder, argumentFolder: argumentFolder, debug: debug == true, activity: activity != false, server: server))
            case .probe(let folder, let php):
                return .configuration(try await probeConfiguration(folder: folder, php: php))
            case .workspaceEnv(let host):
                return .workspaceEnv(try await workspaceEnvPreview(host: host))
            case .siteDatabases(let host):
                return .siteDatabases(try await siteDatabases(host: host))
            case .databaseConnections(let host, let workspace):
                // This request starts no workspace. The database connection that follows starts it.
                return .databaseConnections(try await databaseConnections(host: host, workspace: workspace))
            case .serverDatabases(let target):
                return .databaseSizes(try await serverDatabases(target))
            case .createDatabase(let target, let name):
                return .done(message: try await createDatabase(name, on: target))
            case .wordPressSite(let host):
                return .wordPressSite(try await wordPressSite(host: host))
            case .setUpWordPress(let host, let database, let instance):
                return .done(message: try await setUpWordPress(host: host, database: database, instance: instance))
            case .createWordPressDatabase(let host):
                return .done(message: try await createWordPressDatabase(host: host))
            case .setWordPressDBHost(let host, let value, let user):
                return .done(message: try await setWordPressDBHost(host: host, value: value, user: user))
            case .changeWordPressURLs(let host, let plan):
                return .done(message: try await changeWordPressURLs(host: host, plan: plan))
            case .undoWordPressURLChange(let host, let plan):
                return .done(message: try await undoWordPressURLChange(host: host, plan: plan))
            case .wordPressCopySource(let host):
                return .wordPressCopySource(try await wordPressCopySource(host: host))
            case .turnOffMailPlugins(let host, let folders):
                return .done(message: try await turnOffMailPlugins(host: host, folders: folders))
            case .addWordPressWorkspaceLines(let host, let lines):
                return .done(message: try await addWordPressWorkspaceLines(host: host, lines: lines))
            case .backgroundPreset(let host):
                return .backgroundPreset(try await backgroundPreset(host: host))
            case .retryWorkspace(let host, let name, let newCommands):
                return .done(message: try await retryWorkspace(host: host, name: name, newCommands: newCommands == true))
            case .createWorktree(let folder, let branch, let databases):
                return .done(message: try await createWorktree(folder: folder, branch: branch, databases: databases))
            case .createWorkspace(let folder, let databases):
                return .done(message: try await createWorkspace(folder: folder, databases: databases))
            case .removeWorkspace(let host, let name, let force):
                // A dump can take minutes. So it does not wait in the queue of the changes.
                return .done(message: try await removeWorkspace(host: host, name: name, force: force))
            case .removeWorkspaces(let host, let names):
                // git and the commands before removal can take minutes. So this does not wait in the
                // queue of the changes.
                return .workspaceRemovals(try await removeWorkspaces(host: host, names: names))
            case .stopWorkspace(let host, let name):
                return .done(message: try await stopWorkspace(host: host, name: name))
            case .startWorkspace(let host, let name, let keepAwake):
                return .done(message: try await startWorkspace(host: host, name: name, keepAwake: keepAwake))
            case .setKeepAwake(let host, let name, let keepAwake):
                return .done(message: try await setKeepAwake(host: host, name: name, keepAwake: keepAwake))
            case .workspaceSettings:
                return .workspaceSettings(await stateStore.current().workspaceSettings)
            case .setWorkspaceSettings(let settings):
                return .done(message: try await setWorkspaceSettings(settings))
            case .oldWorkspaces(let host, let days):
                return .oldWorkspaces(try await oldWorkspaces(host: host, days: days))
            case .oldWorkspaceNotices:
                return .oldWorkspaceNotices(try await dueOldWorkspaceNotices())
            case .mergedWorkspaces(let host, let after):
                return .mergedWorkspaces(try await mergedWorkspaces(host: host, after: after))
            case .removeMergedWorkspaces(let host):
                // git and the commands before removal can take minutes. So this does not wait in the
                // queue of the changes.
                return .mergedWorkspaces(try await removeMergedWorkspaces(host: host))
            case .mergedWorkspaceNotices:
                return .mergedWorkspaceNotices(try await dueMergedWorkspaceNotices())
            case .dumps:
                return .dumps(dumps())
            case .emptyTrash:
                return .done(message: try emptyTrash())
            case .restoreDump(let file, let instance, let name):
                // A restore can take minutes, so it does not wait in the queue of the changes.
                return .done(message: try await restoreDump(file, instance: instance, name: name))
            case .importDump(let request):
                // An import can take minutes, so it does not wait in the queue of the changes.
                return try await importDump(request)
            case .inspectDump(let inspection):
                return .dumpInfo(try await inspectDump(inspection))
            case .restorePoints(let target):
                return .restorePoints(await restorePointList(target))
            case .restorePointTargets(let host, let workspace):
                return .restorePointPlaces(try await restorePointPlaces(host: host, workspace: workspace))
            // These can take minutes, so they do not wait in the queue of the changes.
            case .saveRestorePoint(let target, let name, let site):
                return .restorePointSaved(try await saveRestorePoint(target, name: name, reason: agent.map { .agent(name: $0) } ?? .user, site: site))
            case .goBackToRestorePoint(let id):
                return .wentBack(try await goBack(to: id))
            case .exportDatabase(let export):
                return .exported(try await exportDatabase(export))
            case .prepareCommand(let check):
                return .commandDatabase(try await commandDatabase(check))
            case .saveBeforeCommand(let database, let command):
                return .restorePointSaved(try await saveRestorePoint(database.target, name: nil, reason: .command(command), site: database.site))
            case .keepRestorePoint(let id, let stays):
                return .done(message: try setStays(stays, restorePoint: id))
            case .removeRestorePoint(let id):
                return .done(message: try await removeRestorePoint(id))
            case .restorePointSettings:
                return .restorePointSettings(await stateStore.current().restorePointSettings)
            case .setRestorePointSettings(let settings):
                return .done(message: try await setRestorePointSettings(settings))
            case .mailStatus:
                return .mailStatus(try await mailStatus())
            case .clearOutbox:
                return .done(message: clearOutbox())
            case .setMailSettings(let settings):
                return .done(message: try await serialWeb { try await self.setMailSettings(settings) })
            case .acknowledgeRemovedMails:
                mailRouter.outbox.resetRemovedCount()
                return .done(message: "The count of the removed mails starts again at 0.")
            case .siteMail(let host):
                return .siteMail(await siteMail(host: host))
            case .sendMailToNexus(let host):
                return .done(message: try await sendMailToNexus(host: host))
            case .restoreMailSettings(let host):
                return .done(message: try await restoreMailSettings(host: host))
            case .useNexusInfo(let host):
                return .useNexusInfo(await useNexusInfo(host: host))
            case .useNexus(let request):
                // A copy can take minutes, so it does not wait in the queue of the changes.
                return .done(message: try await useNexus(request))
            case .herdMovePlan:
                return .herdMovePlan(await herdMovePlan())
            case .moveFromHerd(let request):
                return .done(message: try await moveFromHerd(request))
            case .serviceList:
                return .serviceList(try await serviceList())
            case .tasks:
                return .tasks(taskList())
            case .dumpList(let place):
                return .dumpList(await dumpList(place: place))
            case .requestDumps(let request, let afterNumber):
                return .caughtDumps(dumpStore.dumps(request: request, afterNumber: afterNumber))
            case .requestEntries(let request, let afterNumber, let kinds):
                // The tags of an HTTP call need no bodies, and a request can hold megabytes of them.
                return .caughtDumps(dumpStore.dumps(request: request, afterNumber: afterNumber, kinds: kinds).map { entry in entry.kind == .http ? entry.withoutTree : entry })
            case .clearCaughtDumps(let place):
                return clearCaughtDumps(place: place)
            case .removeCaughtDump(let number):
                return removeCaughtDump(number: number)
            case .removeDumpedRequest(let id):
                return removeDumpedRequest(id: id)
            case .openCaughtDumpFile(let number):
                return await openCaughtDumpFile(number: number)
            case .setDumpSettings(let settings):
                return .done(message: try await serialWeb { try await self.setDumpSettings(settings) })
            case .newDumps(let place, let after):
                return dumpStore.newDumps(place: place, after: after).map(NexusResponse.dumpBatch) ?? .failure(message: DumpList.notLoadedText)
            case .lastDumps(let place, let limit, let through):
                return dumpStore.lastDumps(place: place, limit: limit, through: through).map(NexusResponse.dumpBatch) ?? .failure(message: DumpList.notLoadedText)
            case .dumpPlace(let host):
                return dumpPlace(host: host)
            case .dumpState(let place):
                await startDumpPage(portWait: .zero)
                return .dumpState(dumpState(place: place, settings: await stateStore.current().dumpSettings))
            case .shares:
                return .shares(await shareInfos())
            case .sharePreview(let host):
                return .sharePreview(try await sharePreview(host: host))
            case .startShare(let start):
                // A start can take a minute. So it does not wait in the queue of the changes. It takes
                // that queue only for the ports and nginx.
                return .share(try await startShare(start))
            case .stopShare(let host):
                return .done(message: await stopShare(host: host))
            case .stopAllShares(let appQuit):
                return .done(message: await stopAllShares(reason: appQuit ? .appQuit : .stopped))
            case .setShareDefaults(let options):
                return .done(message: try await setShareDefaults(options))
            case .rebuildShare(let host):
                return .done(message: try await rebuildShare(host: host))
            case .shareRequest(let id):
                return shareRequest(id: id)
            case .clearLinkRequests(let host):
                return await clearLinkRequests(host: host)
            case .checkOwnDomain(let domain):
                return .ownDomainCheck(try await checkOwnDomain(domain))
            case .connectOwnDomain(let domain):
                return .done(message: try await connectOwnDomain(domain))
            case .cancelOwnDomain:
                return .done(message: await cancelOwnDomain())
            case .disconnectOwnDomain:
                return .ownDomainRemoval(try await disconnectOwnDomain())
            case .fromAgent:
                return .unreadableRequest
            }
        } catch let conflict as PortConflict {
            return .portInUse(conflict)
        } catch let settings as PHPSettingsError {
            return .invalidSettings(settings)
        } catch let lines as SiteLinesError {
            return .invalidSiteLines(lines)
        } catch let stopped as TaskStopped {
            return .stopped(message: stopped.description)
        } catch let failed as SiteCreationFailed {
            return .siteNotCreated(failed.failure)
        } catch let missing as ToolNotInstalled {
            return .toolNotInstalled(message: missing.description)
        } catch {
            return .failure(message: ErrorText.plain(error))
        }
    }

    // Runs the requests that change services or sites one at a time. The actor answers other
    // requests while one waits for a process. Without the queue, a second change could run in
    // that time and a rollback of the first change could undo it.
    func serialWeb<Result: Sendable>(_ operation: @escaping @Sendable () async throws -> Result) async throws -> Result {
        try await webQueue.run(operation).value
    }

    // Starts the DNS server, the web services that the sites need, and every other service that
    // ran when nexusd stopped the last time. The services that "Stop all services" stopped wait
    // for "Start stopped services" (D63).
    public func startEnabledServices() async {
        await observeSupervisor()
        readRestorePoints()
        // A database server of a workspace uses the program of its instance. So the clean stop of
        // the services also reaches it, before the background processes get SIGKILL.
        await endServicesOfEarlierRun()
        await endProcessesOfEarlierRun()
        await endSharesOfEarlierRun()
        removeOwnDomainLeftovers()
        await forgetLinkRequestsOfEarlierRun()
        await removeClonesOfEarlierRun()
        await beginIdleStops()
        _ = try? await startDNS()
        applyMailSettings(await stateStore.current().mailSettings)
        try? await startMailReceiver()
        await startDumpReceiver()
        phpLinesWrittenAtStart = []
        _ = try? await serialWeb { await self.watchParkedFolders() }
        _ = try? await serialWeb { try await self.applyWeb(.automatic) }
        // The start of the services does not wait for Cloudflare (4h).
        Task { await self.resumeOwnDomainLinks() }
        _ = try? await serialWeb { await self.prepareDumpLibrary() }

        let state = await stateStore.current()
        for id in state.enabledServices.subtracting(state.stoppedByStopAll).sorted() {
            _ = try? await start(id)
        }

        sitesChanged()
        startDevServerChecks()
        startRestorePointChecks()
        // A watcher from before the start has the list without the receiver and the library.
        await publishDumpList()
    }

    public static let shutdownCause = "stop of nexusd"

    public func shutdown(cause: String = shutdownCause) async {
        updateWatch?.cancel()
        devServerCheck?.cancel()
        accessLogWatch?.stop()
        shareCheck?.cancel()
        shareLogWatch?.stop()
        linkRequestLogWatch?.stop()
        powerWatch?.stop()
        await stopOwnDomainSetup(within: .seconds(5))
        stopShareVite()
        helperRetry?.cancel()
        await stopAllForGood(cause: cause)

        for watcher in watchers.values {
            watcher.finish()
        }
        watchers = [:]
    }

    // The stop of nexusd and the end of the removal of Nexus. Each client that waits at the gate of
    // the database ports gets the reason first. The background processes and the services stop at
    // the same time. The background processes start nothing new after this point.
    private func stopAllForGood(cause: String) async {
        parkedWatcher?.stop()
        parkedWatcher = nil
        stopWatchingWorktrees()
        await stopRestorePointWrites()
        await serverGate.end(reason: Self.gateEndText)
        await processSupervisor.closeForGood()
        await ProcessSupervisor.stopAll(of: [processSupervisor, supervisor], cause: cause)
        stopDNS()
        stopMailReceiver()
        stopDumpReceiver()
        mailRetry?.cancel()
    }

    // nexus status shows a running DNS server as failed while macOS does not send it the names,
    // because the names of the sites do not work then.
    private func serviceStatus() async throws -> [ServiceStatus] {
        let dnsProblem = await dnsNamesProblem()

        return try await services().map { runtime, status in
            guard runtime == nil, let dnsProblem else {
                return status
            }

            return ServiceStatus(id: status.id, displayName: status.displayName, ports: status.ports, state: .failed(reason: dnsProblem))
        }
    }

    // DNS has no runtime. Each service has its real state here.
    private func services(installed: [InstalledRuntime]? = nil) async throws -> [(runtime: InstalledRuntime?, status: ServiceStatus)] {
        let supervised = Dictionary(uniqueKeysWithValues: await supervisor.status().map { ($0.id, $0) })
        var all: [(runtime: InstalledRuntime?, status: ServiceStatus)] = [(nil, await dnsStatus())]

        for runtime in await serviceRuntimes(of: installed) {
            guard let id = catalog.serviceID(for: runtime) else {
                continue
            }

            if let status = supervised[id], status.state.isActive {
                all.append((runtime, ServiceStatus(id: id, displayName: status.displayName, ports: try await shownPorts(status.ports, of: runtime), state: status.state)))
                continue
            }

            // A service that does not run shows the ports of its next start, not those of its
            // last run.
            let ports = try await self.ports(for: runtime)
            let definition = catalog.definition(for: runtime, ports: ports)
            let state = supervised[id]?.state ?? .stopped
            all.append((runtime, ServiceStatus(id: id, displayName: definition?.displayName ?? id, ports: try await shownPorts(definition?.ports ?? [], of: runtime), state: state)))
        }

        return all.sorted { $0.status.id < $1.status.id }
    }

    // True while nexusd stops, while "Stop all services" runs and while its services do not run.
    // No program of a workspace starts then.
    func servicesAreStopped() async -> Bool {
        if watchingStopped || stoppingAllServices {
            return true
        }

        return await waitsForStoppedServices()
    }

    // True while a service of the list of "Stop all services" does not run. DNS runs again after a new
    // start of nexusd, and a removed package has no service. These do not count. "Stop all services"
    // with no service that runs has an empty list, so processesWaitForAService holds that request.
    func waitsForStoppedServices() async -> Bool {
        let stopped = await stateStore.current().stoppedByStopAll

        guard !processesWaitForAService else {
            return true
        }

        guard !stopped.isEmpty else {
            return false
        }

        guard let all = try? await services() else {
            return true
        }

        return all.contains { !$0.status.state.isActive && stopped.contains($0.status.id) }
    }

    func serviceList() async throws -> ServiceList {
        let installed = await installer.installedRuntimes()
        let all = try await services(installed: installed)
        let dnsProblem = await dnsNamesProblem()
        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site)
        var services: [ServiceInfo] = []

        for (runtime, status) in all {
            guard let runtime else {
                let note = HostName.usesHostsFile(state.tld)
                    ? "\(HostName.hostsFileReason(state.tld)) This DNS server does not answer them."
                    : "The DNS server answers 127.0.0.1 for every name that ends in .\(state.tld). /etc/resolver/\(state.tld) sends these names to this port."
                services.append(ServiceInfo(id: status.id, name: Self.dnsServiceID, line: "", version: "", ports: status.ports, state: status.state, problem: dnsProblem, note: note))
                continue
            }

            let tools = ServiceCatalog.databaseKind(of: runtime).map { DatabaseTools(id: status.id, kind: $0, runtime: runtime) }
            let ownsData = tools != nil || runtime.name == "redis" || runtime.name == "mailpit"
            var account: DatabaseAccount?
            if let tools {
                account = try await self.account(of: tools)
            }

            let details = webDetails(of: runtime, state: state, sites: sites)
            let mail = runtime.name == "mailpit" ? mailDetails(running: status.state.isActive) : nil
            let debugProblem = await xdebugProblem(of: runtime, phpRuns: status.state.isActive)
            services.append(ServiceInfo(
                id: status.id,
                name: runtime.name,
                line: runtime.line,
                version: runtime.version,
                ports: status.ports,
                state: status.state,
                problem: mail?.problem ?? debugProblem,
                portConflict: status.state.isActive ? nil : portConflicts[status.id] ?? mail?.conflict,
                logFile: paths.log(status.id).path(percentEncoded: false),
                dataFolder: ownsData ? catalog.dataFolder(for: runtime).path(percentEncoded: false) : nil,
                account: account,
                toggles: details.toggles,
                customSettings: details.customSettings,
                usedBy: details.usedBy,
                note: details.note
            ))
        }

        let stopped = all.map(\.status).filter { !$0.state.isActive && state.stoppedByStopAll.contains($0.id) }.map(\.id)
        return ServiceList(
            services: services,
            stoppedByStopAll: stopped,
            lanAccess: state.lanAccess,
            newInstanceAccount: state.newInstanceAccount,
            build: build,
            updateBuild: updateBuild,
            installed: installed.map { "\($0.name) \($0.line) \($0.version)" }.sorted(),
            herdPorts: herdPorts
        )
    }

    // One runtime for each service. nginx and Apache use the newest installed version line.
    // The service list gives the runtimes that it read already. So it reads the folder one time.
    func serviceRuntimes(of installed: [InstalledRuntime]? = nil) async -> [InstalledRuntime] {
        var byID: [String: InstalledRuntime] = [:]
        let runtimes: [InstalledRuntime]

        if let installed {
            runtimes = installed
        } else {
            runtimes = await installer.installedRuntimes()
        }

        for runtime in runtimes {
            guard let id = catalog.serviceID(for: runtime) else {
                continue
            }

            if let current = byID[id], VersionLine.isOlder(runtime.line, than: current.line) {
                continue
            }
            byID[id] = runtime
        }

        return byID.values.sorted { $0.name < $1.name }
    }

    func ports(for runtime: InstalledRuntime) async throws -> [String: Int] {
        var ports: [String: Int] = [:]

        for requirement in catalog.portRequirements(for: runtime) {
            ports[requirement.key] = try await stateStore.port(for: requirement.key, standard: requirement.standard)
        }

        return ports
    }

    // A service that the user starts runs again at the next start of nexusd. A restart and
    // "Start stopped services" keep that choice as it was, so a web service that only a site
    // needs stops again with the last site.
    func start(_ id: String, enable: Bool = true) async throws -> String {
        if id == Self.dnsServiceID {
            let message = try await startDNS()
            try await stateStore.update { $0.stoppedByStopAll.remove(id) }
            serviceStarted()
            return message
        }

        servicesStoppedByHand.remove(id)

        if isWebService(id) {
            _ = try await writeWebConfig()
        }

        if id == ServiceCatalog.mailID {
            try await startMailReceiver()
        }

        if let line = ServiceID.phpLine(of: id) {
            _ = try await writePHPConfig(line: line, state: await stateStore.current())
        }

        if let database = await databaseRuntime(id), await supervisor.state(of: id)?.isActive != true {
            try await prepareDatabase(database)
        }

        let message = try await startService(id)
        try await stateStore.update {
            if enable {
                $0.enabledServices.insert(id)
            }
            $0.stoppedByStopAll.remove(id)
        }

        if id == ServiceCatalog.mailID {
            await mailServiceChanged()
            serviceStarted()
            return try await mailStartMessage() ?? message
        }

        serviceStarted()
        return message
    }

    // A sync during the start must not use this. The service is not there yet, so a process would
    // fail again and nothing would start it after that.
    private func serviceStarted() {
        restartFailedProcesses = true
        processesWaitForAService = false
    }

    // Each start of a service comes here, also the start that empties a Redis index of a
    // workspace. So redis.conf is there before redis-server reads it.
    func startService(_ id: String) async throws -> String {
        guard let definition = try await serviceDefinition(id) else {
            throw SupervisorError.unknownService(id)
        }

        if let line = ServiceID.redisLine(of: id) {
            try UserConfigFile.writeIfMissing(RedisConfig.initial, to: paths.redisConfig(line: line))
        }

        do {
            try await supervisor.start(definition)
        } catch SupervisorError.portInUse(let port, let owner) {
            let conflict = PortConflict(service: id, port: port, owner: owner, suggestedPort: await suggestedPort(after: port), portKey: try await portKey(of: id, port: port))
            portConflicts[id] = conflict
            throw conflict
        }

        portConflicts[id] = nil

        if let line = ServiceID.phpLine(of: id) {
            await syncXdebug(line: line)
        }

        if definition.ports.isEmpty {
            return "\(definition.displayName) runs."
        }

        try await waitForConnections(definition)
        try await waitForQueries(id, definition)
        try await openMongoDB(id, definition)
        await endInterruptedWork(on: .instance(id))
        return "\(definition.displayName) runs on port \(EnglishList.joined(definition.ports.map(String.init)))."
    }

    // PostgreSQL accepts a connection while it starts up, and it then refuses each query.
    func waitForQueries(_ id: String, _ definition: ServiceDefinition) async throws {
        guard let tools = await databaseRuntime(id), tools.kind == .postgresql, let port = definition.ports.first else {
            return
        }

        guard try await takesQueries(tools, port: port, until: .now + definition.startTimeout) else {
            throw SupervisorError.launchFailed("\(definition.displayName) does not take queries on port \(port). See \(definition.logFile.path(percentEncoded: false)).")
        }
    }

    // pg_isready exits with 0 when the server takes queries.
    func takesQueries(_ tools: DatabaseTools, port: Int, until deadline: ContinuousClock.Instant) async throws -> Bool {
        let ready = Command(executable: tools.bin("pg_isready"), arguments: ["-q", "-h", "127.0.0.1", "-p", String(port)])

        while (try? await CommandRunner.run(ready)) == nil {
            guard ContinuousClock.now < deadline else {
                return false
            }

            try await Task.sleep(for: .milliseconds(50))
        }

        return true
    }

    // The definition for the next start of a service, with the ports of the state.
    func serviceDefinition(_ id: String) async throws -> ServiceDefinition? {
        guard let runtime = await serviceRuntimes().first(where: { catalog.serviceID(for: $0) == id }) else {
            return nil
        }

        return catalog.definition(for: runtime, ports: try await ports(for: runtime), inboxMails: await stateStore.current().mailSettings.inboxMails)
    }

    // The name of the port for nexus port. A database has one port with the name of its service.
    // nginx and the mail service have more.
    private func portKey(of id: String, port: Int) async throws -> String? {
        guard let runtime = await serviceRuntimes().first(where: { catalog.serviceID(for: $0) == id }) else {
            return nil
        }

        return try await ports(for: runtime).first { $0.value == port }?.key
    }

    // The answer goes back only when the service accepts connections. So a request right after
    // the command does not fail.
    func waitForConnections(_ definition: ServiceDefinition) async throws {
        guard let port = definition.ports.first else {
            return
        }

        let deadline = ContinuousClock.now + definition.startTimeout
        var accepting = PortInspector.acceptsConnections(port)
        while !accepting, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            accepting = PortInspector.acceptsConnections(port)
        }

        guard accepting, case .running = await supervisor.state(of: definition.id) else {
            throw SupervisorError.launchFailed("\(definition.displayName) does not accept connections on port \(port). See \(definition.logFile.path(percentEncoded: false)).")
        }
    }

    private func stop(_ id: String, disable: Bool = true, cause: String) async throws -> String {
        if id == Self.dnsServiceID {
            stopDNS()
            try await stateStore.update { $0.stoppedByStopAll.remove(id) }
            return "The DNS server stopped. It starts again with nexusd, or with: nexus start dns"
        }

        portConflicts[id] = nil
        try await supervisor.stop(id, cause: cause)

        if let line = ServiceID.phpLine(of: id) {
            await syncXdebug(line: line)
        }

        if id == ServiceCatalog.mailID {
            await mailServiceChanged()
        }

        try await stateStore.update {
            if disable {
                $0.enabledServices.remove(id)
            }
            $0.stoppedByStopAll.remove(id)
        }

        if disable, isWebService(id) {
            servicesStoppedByHand.insert(id)
        }

        return "\(id) stopped."
    }

    // The next port above the one in use that is free and that no other Nexus service has.
    func suggestedPort(after port: Int) async -> Int {
        let taken = Set(await stateStore.current().ports.values)
        var candidate = port + 1

        while candidate < 65535, taken.contains(candidate) || !portIsFree(candidate) {
            candidate += 1
        }

        return candidate
    }

    func restart(_ id: String, cause: String) async throws -> String {
        let running = id == Self.dnsServiceID
            ? dnsState.isActive
            : await supervisor.state(of: id)?.isActive == true

        guard running else {
            return try await start(id)
        }

        _ = try await stop(id, disable: false, cause: cause)
        return "Nexus restarted \(id). \(try await start(id, enable: false))"
    }

    // The services stop at the same time, so a database that writes its data to disk does not
    // make the others wait. The services that an earlier "Stop all services" stopped stay in the
    // list (D63). Each one stays in enabledServices or out of it. So "Start stopped services" does
    // not change which services nexusd starts at its next start. Until then, nexusd skips them.
    private func stopAll(cause: String) async throws -> String {
        // A quick link cannot keep its address after a stop of cloudflared. So each link ends, and
        // its record says why (owner, review-4ab question 15). This request holds the queue.
        await endShares(activeShareIDs(), reason: .stopped, holdsWebQueue: true)

        let running = try await services().map(\.status).filter(\.state.isActive).map(\.id)

        guard !running.isEmpty else {
            processesWaitForAService = true
            await stopBackgroundProcesses(cause: cause)
            return "No service runs."
        }

        // The background processes stop first, as at a stop of nexusd. A worker then ends its job
        // while its database still runs.
        stoppingAllServices = true
        defer { stoppingAllServices = false }
        await stopBackgroundProcesses(cause: cause)

        let results = await withTaskGroup(of: (id: String, failure: String?).self) { group in
            for id in running {
                group.addTask {
                    do {
                        _ = try await self.stop(id, disable: false, cause: cause)
                        return (id, nil)
                    } catch {
                        return (id, "\(id): \(ErrorText.plain(error))")
                    }
                }
            }

            var results: [(id: String, failure: String?)] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        let stopped = results.filter { $0.failure == nil }.map(\.id)
        let failures = results.compactMap(\.failure).sorted()
        try await stateStore.update { $0.stoppedByStopAll.formUnion(stopped) }

        guard failures.isEmpty else {
            throw RuntimeError.unsupported("Nexus stopped \(Count.text(stopped.count, "service")). These did not stop:\n\(failures.joined(separator: "\n"))")
        }

        return "Nexus stopped \(Count.text(stopped.count, "service")). Start the stopped services again with: nexus start --stopped"
    }

    // A remembered service that runs again, for example DNS after a new start of nexusd, needs
    // no start.
    private func startStopped() async throws -> String {
        let stopped = Set(try await services().map(\.status).filter { !$0.state.isActive }.map(\.id))
        try await stateStore.update { $0.stoppedByStopAll.formIntersection(stopped) }
        let waiting = await stateStore.current().stoppedByStopAll.sorted()

        guard !waiting.isEmpty else {
            return "No service to start. This starts only the services that \"Stop all services\" stopped."
        }

        var failures: [String] = []
        for id in waiting {
            do {
                _ = try await start(id, enable: false)
            } catch {
                failures.append("\(id): \(ErrorText.plain(error))")
            }
        }

        guard failures.isEmpty else {
            let started = waiting.count - failures.count
            throw RuntimeError.unsupported("Nexus started \(Count.text(started, "service")). These did not start:\n\(failures.joined(separator: "\n"))")
        }

        return "Nexus started \(Count.text(waiting.count, "service"))."
    }

    func setPort(_ id: String, _ port: Int) async throws -> String {
        try checkPort(port, for: [id], in: await stateStore.current())

        let names = await portNames()
        guard names.contains(id) else {
            if id == ServiceCatalog.nginxID {
                throw RuntimeError.unsupported("nginx has two ports. Run: nexus port http <port>, or: nexus port https <port>")
            }
            if ServiceID.phpLine(of: id) != nil {
                throw RuntimeError.unsupported("PHP has no port. nginx and Apache reach it through a socket.")
            }
            if id == ServiceCatalog.mailID {
                throw RuntimeError.unsupported("The mail service has three ports. Run: nexus port smtp <port>, nexus port inbox <port>, or: nexus port mailpit-smtp <port>")
            }
            throw RuntimeError.unsupported("Nexus has no port named \(id). The ports are: \(names.sorted().joined(separator: ", ")).")
        }

        let nginxPortKeys = [ServiceCatalog.httpPortKey, ServiceCatalog.httpsPortKey]
        let service = nginxPortKeys.contains(id) ? ServiceCatalog.nginxID : Self.mailPortKeys.contains(id) ? ServiceCatalog.mailID : id
        let earlierConflict = portConflicts[service]
        let isServer = Self.herdServerKinds.contains { id.hasPrefix("\($0)-") }
        let statePort = await stateStore.current().ports[id]
        let oldPort = isServer ? publishedServices?.services.first { $0.id == id }?.ports.first ?? statePort : nil
        let message = try await applyPort(id, port, of: service)
        clearConflict(of: service, ifStill: earlierConflict)

        guard let oldPort, oldPort != port else {
            return message
        }

        let hosts = Self.sitesNaming(port: oldPort, of: id, in: resolvedSites(await stateStore.current()).map(\.site))
        return hosts.isEmpty ? message : "\(message)\n\(Self.oldPortText(hosts: hosts, port: oldPort))"
    }

    // nexus port changes no .env (A11 of group 12). So the message names each Laravel site whose
    // .env still reaches the old port of the server, with the command that changes it.
    static func sitesNaming(port: Int, of service: String, in sites: [Site]) -> [String] {
        sites.filter { $0.kind == .php && PHPProject.type(of: $0) == .laravel }.compactMap { site in
            let env = EnvFile.values(of: URL(filePath: ProjectFolder.projectFolder(of: site), directoryHint: .isDirectory).appending(path: ".env"))
            return envPort(env, of: service) == port ? site.host : nil
        }
    }

    // A key without a value uses the standard port of Laravel. A connection to another computer or
    // through a socket does not reach the port of this server.
    static func envPort(_ env: [String: String], of service: String) -> Int? {
        let localHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

        if ServiceID.redisLine(of: service) != nil {
            let usesRedis = env["REDIS_PORT"] != nil || HerdMovePlanner.redisDrivers.contains { env[$0] == "redis" }

            guard usesRedis, localHosts.contains(env["REDIS_HOST"] ?? "127.0.0.1") else {
                return nil
            }

            return env["REDIS_PORT"].flatMap(Int.init) ?? ServiceCatalog.redisStandardPort
        }

        let family = { (kind: String) in kind == "mariadb" ? "mysql" : kind }

        guard let kind = HerdMovePlanner.databaseKinds[env["DB_CONNECTION"] ?? ""],
              service.hasPrefix("\(family(kind))-") || (family(kind) == "mysql" && service.hasPrefix("mariadb-")),
              localHosts.contains(env["DB_HOST"] ?? "127.0.0.1"),
              (env["DB_SOCKET"] ?? "").isEmpty else {
            return nil
        }

        return env["DB_PORT"].flatMap(Int.init) ?? HerdMovePlanner.standardPort(of: kind)
    }

    static func oldPortText(hosts: [String], port: Int) -> String {
        let command = hosts.count == 1 ? "nexus site use-nexus \(hosts[0])" : "nexus site use-nexus <host>"
        return "The .env of \(EnglishList.joined(hosts)) still \(hosts.count == 1 ? "names" : "name") port \(port). Change it with: \(command)"
    }

    // The conflict goes only after a change that worked. A failed change keeps it, so the app still
    // shows why the service does not run. A new conflict of the change itself stays too.
    private func clearConflict(of service: String, ifStill earlierConflict: PortConflict?) {
        if portConflicts[service] == earlierConflict {
            portConflicts[service] = nil
        }
    }

    private func applyPort(_ id: String, _ port: Int, of service: String) async throws -> String {
        if id == Self.dnsServiceID {
            return try await setDNSPort(port)
        }

        if Self.webPortKeys.contains(id) {
            return try await setWebPort(id, port)
        }

        if id == ServiceCatalog.smtpPortKey {
            return try await setSMTPPort(port)
        }

        try await stateStore.update { $0.ports[id] = port }

        if await supervisor.state(of: service)?.isActive == true {
            return "\(service) gets port \(port) at its next start. Run: nexus restart \(service)"
        }

        return "\(id) uses port \(port)."
    }

    // Both ports change with one restart of nginx, so nginx never runs with only one of them.
    private func setWebPorts(http: Int, https: Int) async throws -> String {
        guard http != https else {
            throw RuntimeError.unsupported("HTTP and HTTPS need two different ports.")
        }

        let ports = [ServiceCatalog.httpPortKey: http, ServiceCatalog.httpsPortKey: https]
        let state = await stateStore.current()

        for port in [http, https] {
            try checkPort(port, for: Set(ports.keys), in: state)
        }

        guard await portNames().contains(ServiceCatalog.httpPortKey) else {
            throw RuntimeError.unsupported("nginx is not installed. Run: nexus install nginx 1.30")
        }

        let earlierConflict = portConflicts[ServiceCatalog.nginxID]
        try await setNginxPorts(ports)
        clearConflict(of: ServiceCatalog.nginxID, ifStill: earlierConflict)
        return "nginx uses port \(http) for HTTP and \(https) for HTTPS."
    }

    private func checkPort(_ port: Int, for keys: Set<String>, in state: EngineState) throws {
        guard (1...65535).contains(port) else {
            throw RuntimeError.unsupported("\(port) is not a valid port.")
        }

        if let other = state.ports.first(where: { !keys.contains($0.key) && $0.value == port })?.key {
            throw RuntimeError.unsupported("Port \(port) belongs to \(other) already.")
        }
    }

    // The names that nexus port accepts: dns and the port keys of the installed services.
    private func portNames() async -> Set<String> {
        let keys = await installer.installedRuntimes().flatMap { catalog.portRequirements(for: $0).map(\.key) }
        return Set(keys).union([Self.dnsServiceID])
    }

    func install(name: String, line: String) async throws -> String {
        // The check comes before the download of the manifest. That download can take long while
        // other packages download.
        if installTargets.contains("\(name)-\(line)") {
            return try await joinInstall(name: name, line: line)
        }

        guard let package = try await manifest().package(named: name, line: line) else {
            throw RuntimeError.unsupported("The manifest has no \(name) \(line).")
        }

        return try await install(package)
    }

    // The download is a task that the user can stop (part 6f). An update of a version line that
    // runs stops its service only for the change of the folder, and starts it again. The task
    // ends after that change. So the app shows the download until the new folder is in place.
    func install(_ package: ManifestPackage) async throws -> String {
        let name = package.name
        let line = package.line
        let current = await installer.installed(name: name, line: line)
        if let current, current.isSameBuild(as: package) {
            return "\(name) \(current.version) is installed already in \(current.folder.path(percentEncoded: false))"
        }

        // The check and the insert have no wait between them. So two requests on the actor
        // cannot both pass.
        let target = "\(name)-\(line)"
        guard !installTargets.contains(target) else {
            return try await joinInstall(name: name, line: line)
        }

        if let current, let id = catalog.serviceID(for: current) {
            try refuseUpdateDuringCopy(of: id, package: "\(name) \(line)")
        }

        installTargets.insert(target)
        defer { installTargets.remove(target) }

        let installer = installer
        let work = TaskWork.install(name: name, line: line, version: package.version, update: current != nil)
        let stopped = current.map { "The update of \(name) \(line) stopped. \(name) \($0.version) stays." } ?? "The download of \(name) \(line) stopped. Nexus installed nothing."
        let runtime = try await runTask(work, stopped: { stopped }) { progress in
            progress.update { $0.total = package.size.map(Int64.init) }

            let prepared = try await installer.prepare(package) { download in
                progress.update { values in
                    values.completed = download.received
                    values.total = download.expected ?? values.total
                }
            }

            // The change of the folder runs in a task of its own. A stop that comes now does
            // not stop it. So a service never stays stopped halfway through an update.
            return try await Task { try await self.serialWeb { try await self.replaceRuntime(with: prepared) } }.value
        }

        let folder = runtime.folder.path(percentEncoded: false)

        // The list goes out after the mail receiver starts. So it shows the state of the receiver.
        // The tools belong to each MongoDB. They come here when they are not there yet.
        let tools = name == "mongodb" ? await installToolsOfMongoDB() : ""

        guard let current else {
            let installed = "\(runtime.name) \(runtime.version) is installed in \(folder)"
            let message = name == "mailpit" ? await receiveMail(after: installed) : installed
            servicesChanged()
            return message + tools
        }

        servicesChanged()

        guard current.version != runtime.version else {
            return "\(runtime.name) \(runtime.line) is updated to a new build of \(runtime.version) in \(folder)\(tools)"
        }

        return "\(runtime.name) \(runtime.line) is updated from \(current.version) to \(runtime.version) in \(folder)\(tools)"
    }

    // A second request for a package that downloads waits for the first one, and gets its result.
    // The first run of the app, a nexus command and an agent can ask for the same package.
    private func joinInstall(name: String, line: String) async throws -> String {
        while installTargets.contains("\(name)-\(line)") {
            try await Task.sleep(for: .milliseconds(250))
        }

        guard let runtime = await installer.installed(name: name, line: line) else {
            throw RuntimeError.unsupported("The other install of \(name) \(line) ended, and \(name) \(line) is not installed. Try again.")
        }

        return "\(runtime.name) \(runtime.version) is installed in \(runtime.folder.path(percentEncoded: false))"
    }

    private func replaceRuntime(with prepared: PreparedRuntime) async throws -> InstalledRuntime {
        guard let id = catalog.serviceID(for: prepared.runtime) else {
            return try await installer.commit(prepared)
        }

        let running = await supervisor.state(of: id)?.isActive == true

        if running {
            do {
                try refuseUpdateDuringCopy(of: id, package: "\(prepared.runtime.name) \(prepared.runtime.line)")
            } catch {
                await installer.discard(prepared)
                throw error
            }
        }

        updatingServices.insert(id)
        defer { updatingServices.remove(id) }
        discardSpareClones(of: id)

        let cause = Self.updateCause(of: id)

        // The servers of the workspaces run from this package, also when its instance is stopped.
        await stopWorkspaceServers(of: id, cause: cause)

        guard running else {
            return try await installer.commit(prepared)
        }

        do {
            _ = try await stop(id, disable: false, cause: cause)
        } catch {
            await installer.discard(prepared)
            throw RuntimeError.unsupported("Nexus did not update \(prepared.runtime.name) \(prepared.runtime.line), because \(id) did not stop. \(ErrorText.plain(error))")
        }

        let runtime: InstalledRuntime
        do {
            runtime = try await installer.commit(prepared)
        } catch {
            _ = try? await start(id, enable: false)
            throw error
        }

        do {
            _ = try await start(id, enable: false)
        } catch {
            throw RuntimeError.unsupported("\(runtime.name) \(runtime.line) is updated to \(runtime.version), but \(id) did not start again. \(ErrorText.plain(error))")
        }

        return runtime
    }

    // An update stops the instance. A copy into that instance would then fail with an error
    // that does not say why.
    private func refuseUpdateDuringCopy(of id: String, package: String) throws {
        guard copyRuns(into: id) else {
            return
        }

        throw RuntimeError.unsupported("Nexus did not update \(package), because a database copy into \(id) runs. Update it after the copy, or stop the copy first.")
    }

    private func remove(name: String, line: String) async throws -> String {
        guard let runtime = await installer.installed(name: name, line: line) else {
            throw RuntimeError.unsupported("\(name) \(line) is not installed.")
        }

        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site)

        if name == "php", let site = sites.first(where: { $0.usedPHP == line }) {
            throw RuntimeError.unsupported("\(site.host) uses PHP \(line). Give it another PHP version first: nexus site edit \(site.host) --php <version>")
        }

        // A new project in a parked folder gets the settings of that folder.
        if name == "php", let parked = state.parked.first(where: { $0.php == line }) {
            throw RuntimeError.unsupported("The new projects in \(parked.folder.path(percentEncoded: false)) get PHP \(line). Park the folder again with another PHP version first: nexus unpark, then nexus park --php <version>")
        }

        if name == MongoDBToolsPackage.name, let mongoDB = await installer.installedRuntimes().first(where: { $0.name == "mongodb" }) {
            throw RuntimeError.unsupported("MongoDB \(mongoDB.line) needs the MongoDB tools for its imports and dumps. They go with the last MongoDB: nexus remove mongodb <version>")
        }

        let otherLines = await installer.installedRuntimes().filter { $0.name == name && $0.line != line }
        if name == "nginx", otherLines.isEmpty, let site = sites.first {
            throw RuntimeError.unsupported("Every site needs nginx, for example \(site.host). Remove the sites first.")
        }

        if name == "httpd", otherLines.isEmpty, let site = sites.first(where: \.usesApache) {
            throw RuntimeError.unsupported("\(site.host) uses Apache. Move it to nginx first: nexus site edit \(site.host) --server nginx")
        }

        if name == "httpd", otherLines.isEmpty, let parked = state.parked.first(where: { $0.server == .apache }) {
            throw RuntimeError.unsupported("The new projects in \(parked.folder.path(percentEncoded: false)) get Apache. Park the folder again with nginx first: nexus unpark, then nexus park --server nginx")
        }

        // cloudflared runs from this folder while a link starts or is open (group 4, 4a).
        if name == CloudflaredPackage.name, let link = state.shares.first(where: \.state.isActive) {
            throw RuntimeError.unsupported(ShareText.Cloudflared.inUse(host: link.host))
        }

        if let id = catalog.serviceID(for: runtime), await supervisor.state(of: id)?.isActive == true {
            throw RuntimeError.unsupported("Stop \(id) first. It uses \(name) \(line).")
        }

        // The servers of the workspaces run from this package, and a dump of a removal needs it too.
        if let id = catalog.serviceID(for: runtime) {
            let workspaces = state.worktrees.values.flatMap(\.workspaces).filter { workspace in
                workspace.servers.contains { $0.instance == id }
            }

            if let workspace = workspaces.first {
                throw RuntimeError.unsupported("The workspace \(workspace.name) has a database server of \(id). Remove that workspace first.")
            }

            if let removal = state.databaseRemovals.first(where: { $0.server.instance == id }) {
                throw RuntimeError.unsupported("Nexus still removes the database server of the workspace \(removal.workspace). Try again when that is complete.")
            }
        }

        try await installer.remove(name: name, line: line)

        // The tools came with the first MongoDB, and the Packages screen does not show them.
        if name == "mongodb", otherLines.isEmpty {
            try? await installer.remove(name: MongoDBToolsPackage.name, line: MongoDBToolsPackage.line)
        }

        servicesChanged()

        if name == "mailpit", await mailRuntime() == nil {
            stopMailReceiver()
            mailReceiverConflict = nil
        }

        let data = catalog.dataFolder(for: runtime)
        let dataPath = data.path(percentEncoded: false)

        // A Redis gets an empty data folder before its first start. That folder holds no data.
        if (try? FileManager.default.contentsOfDirectory(atPath: dataPath))?.isEmpty == true {
            try? FileManager.default.removeItem(at: data)
        }

        guard FileManager.default.fileExists(atPath: dataPath) else {
            return "\(name) \(line) is removed."
        }

        return "\(name) \(line) is removed. Its data folder stays: \(dataPath)"
    }

    // A manifest without a valid signature, or older than the newest one that nexusd accepted,
    // installs nothing (group 8). The installed packages keep working. The crash reports send only
    // crashes, so the Packages screen shows the problem (owner, 2026-11-25).
    func manifest() async throws -> Manifest {
        let manifest = try await manifestSource.manifest(from: stateStore.current().manifestURL)
        let newest = await stateStore.current().newestManifest

        if let newest, manifest.generated < newest {
            throw SignedManifest.Problem.older(than: newest)
        }

        if newest != manifest.generated {
            try await stateStore.update { $0.newestManifest = manifest.generated }
        }

        lastManifest = (.now, manifest)
        return manifest
    }
}

// The events that nexusd sends to the app without a request.
extension NexusEngine {
    static let publishInterval: Duration = .milliseconds(250)

    // The stream starts with the current services and sites. A new watcher makes every watcher
    // get these lists again. That does no harm. Only the new watcher gets the dump list, because
    // the others have it already. The watcher is in the list before the read of the settings. So a
    // new setting in that time reaches it too.
    public func events() async -> AsyncStream<NexusEvent> {
        await observeSupervisor()
        checkForUpdate()

        let (stream, continuation) = AsyncStream.makeStream(of: NexusEvent.self)
        let id = UUID()
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeWatcher(id) }
        }

        let dumpHead = dumpState(place: nil, settings: await stateStore.current().dumpSettings)
        continuation.yield(.dumpList(dumpHead.list(of: dumpStore.listAndCursor())))

        continuation.yield(.restorePoints(await restorePointList(nil)))

        // The other watchers can have an older list. Then the next dump list goes to all watchers.
        if watchers.count == 1 {
            publishedDumpHead = dumpHead
        }

        if dumpHead != publishedDumpHead {
            publishedDumpHead = nil
        }

        // A new watcher gets the task list only while a task runs. An app that connects again
        // forgets its old tasks itself.
        publishedServices = nil
        publishedSites = nil
        publishedTasks = TaskList(tasks: [])
        sitesChanged()
        publishTasks()
        return stream
    }

    func publish(_ event: NexusEvent) {
        for watcher in watchers.values {
            watcher.yield(event)
        }

        sendToDumpPages(event)
    }

    var hasWatchers: Bool {
        !watchers.isEmpty
    }

    // A task shows at once when it starts and when it ends. While tasks run, a ticker sends
    // their progress four times each second.
    func addTask(_ task: RunningTask) {
        runningTasks[task.id] = task
        publishTasks()

        guard tasksTicker == nil else {
            return
        }

        tasksTicker = Task {
            while self.hasRunningTasks() {
                try? await Task.sleep(for: Self.publishInterval)
                self.publishTasks()
            }
        }
    }

    func removeTask(_ id: String) {
        runningTasks[id] = nil
        publishTasks()
    }

    private func hasRunningTasks() -> Bool {
        guard runningTasks.isEmpty else {
            return true
        }

        tasksTicker = nil
        return false
    }

    // The info of a task with steps reads its log. Without a watcher nobody reads it.
    private func publishTasks() {
        guard !watchers.isEmpty else {
            return
        }

        let list = taskList()

        guard list != publishedTasks else {
            return
        }

        publishedTasks = list
        publish(.tasks(list))
    }

    func taskList() -> TaskList {
        TaskList(tasks: runningTasks.values.map(\.info).sorted { ($0.started, $0.id) < ($1.started, $1.id) })
    }

    private func removeWatcher(_ id: UUID) {
        watchers[id] = nil
    }

    // Each change of a service reaches the watchers. A new start of Mailpit, also one after a
    // crash, gets the waiting mails.
    func observeSupervisor() async {
        guard !observesSupervisor else {
            return
        }

        observesSupervisor = true
        await supervisor.onChange { [weak self] in
            Task {
                await self?.servicesChanged()
                await self?.mailServiceChanged()
            }
        }

        // The supervisor writes the line of each start, stop and end of a service. Only the
        // database servers of the workspaces have an activity name. The other programs of the
        // workspaces get no line.
        let activity = activity

        await supervisor.onReport { report in
            activity?.write("service", report.text)
        }

        await processSupervisor.onReport { report in
            if report.name != nil {
                activity?.write("workspace", report.text)
            }
        }
    }

    // The app and the nexus command send the same requests. So their cause names them both.
    static func origin(of request: NexusRequest) -> String {
        guard case .fromAgent(let agent, _) = request else {
            return "the app or the nexus command"
        }

        return agent
    }

    // A change during a publish makes the loop run once more. So many changes in a short time
    // give few events, and the last event always has the newest state.
    func servicesChanged() {
        guard !watchers.isEmpty else {
            return
        }

        guard !publishing else {
            publishAgain = true
            return
        }

        publishing = true
        Task { await publishServices() }
    }

    func sitesChanged() {
        publishSites()
        Task { await workspaceSitesChanged() }
    }

    // A new workspace comes here without sitesChanged. Its folder gets its host for the mail and
    // its place for the caught dumps too.
    func publishSites() {
        sitesMayHaveChanged = true
        servicesChanged()
        updateSiteMap()
    }

    // The idle check each minute sends the site list for the last activity and the run state of
    // the workspaces (owner, 2026-11-15). The site map holds no activity, so this publish does not
    // build it again. A new watcher gets a new site list.
    func publishSiteList() {
        guard !watchers.isEmpty else {
            return
        }

        sitesMayHaveChanged = true
        servicesChanged()
    }

    // A change during a build makes the loop run once more. So a burst of changes resolves the
    // sites few times.
    private func updateSiteMap() {
        siteMapMayHaveChanged = true

        guard siteMapBuild == nil else {
            return
        }

        siteMapBuild = Task {
            while self.siteMapMayHaveChanged {
                self.siteMapMayHaveChanged = false
                await self.applySiteMap()
            }

            self.siteMapBuild = nil
        }
    }

    // The blocks of the dump viewer can change with the sites.
    private func applySiteMap() async {
        guard siteMap.set(buildSiteMap(await stateStore.current())) else {
            return
        }

        dumpStore.relocate()
        dumpsChanged()
        await publishDumpList()
    }

    func buildSiteMap(_ state: EngineState) -> SiteMap {
        let sites = resolvedSites(state).map(\.site)
        let workspaces = workspaceSites(state, resolved: sites)
        var map = SiteMap()

        for site in sites {
            map.add(site, place: DumpPlace(site: site.host))
        }

        for (site, place) in zip(workspaces.sites, workspaces.places) {
            map.add(site, place: place)
        }

        return map
    }

    // The supervisor writes the line of each start, stop and end of a service. So a line here comes
    // only for each state of DNS and for each new problem or port conflict. DNS has no supervisor.
    private func logStateChanges(in list: ServiceList) {
        for service in list.services {
            let state: String

            switch service.state {
            case .stopped: state = service.portConflict.map { "stopped, \($0.description)" } ?? "stopped"
            case .running: state = service.problem.map { "running, \($0)" } ?? "running"
            case .restarting(let attempt): state = "restarting, attempt \(attempt)"
            case .failed(let reason): state = "failed, \(reason)"
            }

            let logged = service.id == Self.dnsServiceID ? state : service.portConflict?.description ?? service.problem

            guard loggedStates[service.id] != logged else {
                continue
            }

            loggedStates[service.id] = logged

            if logged != nil {
                activity?.write("service", "\(service.id) \(state)")
            }
        }
    }

    private func publishServices() async {
        repeat {
            publishAgain = false

            if let list = try? await serviceList(), list != publishedServices {
                publishedServices = list
                logStateChanges(in: list)
                publish(.services(list))
            }

            if sitesMayHaveChanged {
                sitesMayHaveChanged = false
                let sites = await siteList()

                if sites != publishedSites {
                    publishedSites = sites
                    publish(.sites(sites))
                }
            }
        } while publishAgain

        publishing = false
    }
}

// The site list goes to the watchers again after each request that can change a site.
private extension NexusRequest {
    var mayChangeSites: Bool {
        switch self {
        case .status, .available, .installed, .rootCertificate, .hosts, .sites, .siteDefaults, .extensions, .modules, .customSettings, .siteLines, .tld(nil), .databases, .databaseSizes, .sourceDatabases, .stopTask, .tool, .probe, .workspaceEnv, .backgroundPreset, .workspaceSettings, .setWorkspaceSettings, .oldWorkspaces, .oldWorkspaceNotices, .mergedWorkspaces, .mergedWorkspaceNotices, .dumps, .emptyTrash, .mailStatus, .clearOutbox, .setMailSettings, .acknowledgeRemovedMails, .siteMail, .sendMailToNexus, .restoreMailSettings, .useNexusInfo, .useNexus, .herdMovePlan, .siteDatabases, .databaseConnections, .serverDatabases, .createDatabase, .wordPressSite, .setUpWordPress, .createWordPressDatabase, .setWordPressDBHost, .changeWordPressURLs, .undoWordPressURLChange, .wordPressCopySource, .turnOffMailPlugins, .addWordPressWorkspaceLines, .serviceList, .tasks, .dumpList, .clearCaughtDumps, .removeCaughtDump, .removeDumpedRequest, .openCaughtDumpFile, .newDumps, .lastDumps, .dumpPlace, .dumpState, .requestDumps, .requestEntries, .shares, .sharePreview, .shareRequest, .checkOwnDomain, .restorePoints, .restorePointTargets, .saveRestorePoint, .goBackToRestorePoint, .keepRestorePoint, .removeRestorePoint, .exportDatabase, .restorePointSettings, .setRestorePointSettings, .prepareCommand: false
        // The app counts the requests of a link in the dump list (group 4, 4f).
        case .clearLinkRequests: false
        case .fromAgent(_, let inner): inner.mayChangeSites
        default: true
        }
    }
}

// DNS, /etc/hosts and the system files that the helper writes.
extension NexusEngine {
    private func dnsPort() async throws -> Int {
        if let port = await stateStore.current().ports[Self.dnsServiceID] {
            return port
        }

        try await stateStore.update { $0.ports[Self.dnsServiceID] = DNSServer.defaultPort }
        return DNSServer.defaultPort
    }

    private func startDNS() async throws -> String {
        let port = try await dnsPort()
        try await bindDNS(port: port)
        await applySystemFiles()

        let tld = await stateStore.current().tld

        guard !HostName.usesHostsFile(tld) else {
            return "The DNS server runs on port \(port). \(HostName.hostsFileReason(tld))"
        }

        return systemFilesProblem.map { "The DNS server runs on port \(port), but macOS does not send .\(tld) names to it yet. \($0)" }
            ?? "The DNS server answers every .\(tld) name on port \(port)."
    }

    // Binds a new server before it stops the old one. So a port that is in use leaves the
    // running server as it is.
    private func bindDNS(port: Int) async throws {
        let server = DNSServer(responder: DNSResponder(tld: await stateStore.current().tld))

        do {
            if dnsServer?.port == port {
                dnsServer?.stop()
            }
            try server.start(port: port)
        } catch {
            if dnsServer?.port == nil {
                dnsState = .failed(reason: ErrorText.plain(error))
            }
            throw error
        }

        dnsServer?.stop()
        dnsServer = server
        dnsState = .running(pid: getpid(), since: .now)
    }

    private func stopDNS() {
        dnsServer?.stop()
        dnsServer = nil
        dnsState = .stopped
    }

    private func setDNSPort(_ port: Int) async throws -> String {
        guard port >= 1024 else {
            throw RuntimeError.unsupported("The DNS server needs a port from 1024 to 65535, because it runs without root.")
        }

        guard dnsState != .stopped else {
            try await stateStore.update { $0.ports[Self.dnsServiceID] = port }
            return "The DNS server uses port \(port) at its next start."
        }

        try await bindDNS(port: port)
        try await stateStore.update { $0.ports[Self.dnsServiceID] = port }
        await applySystemFiles()

        let tld = await stateStore.current().tld
        guard !HostName.usesHostsFile(tld) else {
            return "The DNS server runs on port \(port). \(HostName.hostsFileReason(tld))"
        }

        return systemFilesProblem.map { "The DNS server runs on port \(port), but /etc/resolver does not name it yet. \($0)" }
            ?? "The DNS server runs on port \(port), and /etc/resolver names it."
    }

    private func dnsStatus() async -> ServiceStatus {
        let state = await stateStore.current()
        let port = state.ports[Self.dnsServiceID] ?? DNSServer.defaultPort

        return ServiceStatus(id: Self.dnsServiceID, displayName: "DNS for .\(state.tld)", ports: [port], state: dnsState)
    }

    // The port that /etc/resolver/<tld> names. A dev TLD in /etc/hosts gets no resolver file.
    func resolverPort(for tld: String) -> Int? {
        HostName.usesHostsFile(tld) ? nil : dnsServer?.port
    }

    // A missing resolver file means that .test names do not work, also while the DNS server runs.
    private func dnsNamesProblem() async -> String? {
        guard let systemFilesProblem, dnsState.isActive else {
            return nil
        }

        return "macOS does not send .\(await stateStore.current().tld) names to Nexus yet. \(systemFilesProblem)"
    }

    // Each call waits for the call before it, and reads the state only when its turn comes. So
    // the helper always gets the newest host list last.
    func applySystemFiles() async {
        _ = try? await inSystemFilesTurn { await self.writeSystemFiles() }
    }

    // Every request to the helper waits for the request before it.
    private func inSystemFilesTurn<Result: Sendable>(_ operation: @escaping @Sendable () async throws -> Result) async throws -> Result {
        try await systemFilesQueue.run(operation).value
    }

    // The resolver file names the port of the DNS server, so it is only written while the server
    // runs. The /etc/hosts lines do not need the DNS server, so a refused resolver file does not
    // stop them. The helper does not answer before the user approves it. nexusd then asks it
    // again every few seconds. A resolver file of an old dev TLD goes, because its names do not
    // work anymore.
    func writeSystemFiles() async {
        guard !uninstalling else {
            return
        }

        let state = await stateStore.current()
        var problems: [any Error] = []

        if let port = resolverPort(for: state.tld) {
            do {
                try await helper.send(.setResolver(tld: state.tld, port: port))
            } catch {
                problems.append(error)
            }
        }

        for tld in systemFiles.nexusResolvers where tld != state.tld && tld != tldInChange {
            do {
                try await helper.send(.removeResolver(tld: tld))
            } catch {
                problems.append(error)
            }
        }

        do {
            let hosts = etcHosts(state)
            try await helper.send(.setHosts(hosts))
            writtenHosts = hosts
        } catch {
            problems.append(error)
        }

        let messages = problems.map { String(describing: $0) }
        systemFilesProblem = messages.isEmpty ? nil : Array(Set(messages)).sorted().joined(separator: " ")
        servicesChanged()

        if problems.contains(where: { ($0 as? HelperError)?.isNotReachable == true }) {
            scheduleHelperRetry()
        }
    }

    private func scheduleHelperRetry() {
        guard helperRetry == nil else {
            return
        }

        let delay = helperRetryDelay
        helperRetry = Task {
            try? await Task.sleep(for: delay)
            await self.retryHelper()
        }
    }

    private func retryHelper() async {
        helperRetry = nil
        await applySystemFiles()
    }

    private func addHost(_ name: String) async throws -> String {
        let host = try HostName.validated(name)
        let state = await stateStore.current()

        if HostName.dnsAnswers(host, tld: state.tld) {
            throw RuntimeError.unsupported("\(host) needs no line in /etc/hosts. The DNS server of Nexus answers every .\(state.tld) name.")
        }

        try await stateStore.update { $0.hosts.insert(host) }
        await applySystemFiles()

        return systemFilesProblem.map { "Nexus keeps \(host), but /etc/hosts does not have it yet. \($0)" }
            ?? "/etc/hosts sends \(host) to 127.0.0.1 and ::1."
    }

    private func removeHost(_ name: String) async throws -> String {
        let host = try HostName.validated(name)

        guard await stateStore.current().hosts.contains(host) else {
            throw RuntimeError.unsupported("Nexus has no /etc/hosts line for \(host).")
        }

        try await stateStore.update { $0.hosts.remove(host) }
        await applySystemFiles()

        return systemFilesProblem.map { "Nexus forgot \(host), but its /etc/hosts line stays until the helper answers. \($0)" }
            ?? "/etc/hosts has no line for \(host) now."
    }

    // The dev TLD can change after the first run (D28). Every name in the old TLD gets the new
    // one: the added sites, their aliases and the order of the sidebar. The sites of the parked
    // folders get it from the state. The helper writes the resolver file of the new TLD first.
    // So a helper that refuses it, or that does not answer, changes nothing. The resolver file of
    // the old TLD goes at the next write of the system files.
    func setTLD(_ requested: String) async throws -> String {
        let tld = try HostName.validatedTLD(requested)
        let state = await stateStore.current()
        let old = state.tld

        guard tld != old else {
            return "The dev TLD is .\(tld) already."
        }

        let sites = state.sites.map { $0.movingTLD(from: old, to: tld) }
        let layout = state.siteLayout.map { $0.movingTLD(from: old, to: tld) }
        var names: Set<String> = []

        for host in sites.flatMap(\.hosts) where !names.insert(host).inserted {
            throw RuntimeError.unsupported("Nexus did not change the dev TLD, because two names would become \(host). Remove one of them from its site first.")
        }

        // An added site that takes the name of a parked site hides that site. Only a name that
        // did not hide a parked site before the change counts.
        let parkedBefore = Set(state.parked.flatMap { $0.sites(tld: old) }.map(\.host))
        let parkedAfter = Set(state.parked.flatMap { $0.sites(tld: tld) }.map(\.host))

        for (site, moved) in zip(state.sites, sites) {
            for (before, after) in zip(site.hosts, moved.hosts) where parkedAfter.contains(after) && !parkedBefore.contains(before) {
                throw RuntimeError.unsupported("Nexus did not change the dev TLD, because \(after) would be the name of an added site and of a site in a parked folder. Remove the name from the added site first.")
            }
        }

        guard !uninstalling else {
            throw RuntimeError.unsupported("Nexus did not change the dev TLD, because Nexus is being removed.")
        }

        tldInChange = tld
        defer { tldInChange = nil }

        if let port = resolverPort(for: tld) {
            do {
                try await inSystemFilesTurn { try await self.helper.send(.setResolver(tld: tld, port: port)) }
            } catch {
                throw RuntimeError.unsupported("Nexus did not change the dev TLD, because /etc/resolver/\(tld) was not written. Nothing changed. \(ErrorText.plain(error))")
            }
        }

        var warnings: [String]
        do {
            warnings = try await changeWeb(.setting) { state in
                state.tld = tld
                state.sites = sites
                state.siteLayout = layout
            }
        } catch {
            tldInChange = nil
            await applySystemFiles()
            throw error
        }

        try await setUpWorkspacesAgain(keys: Set(await stateStore.current().worktrees.keys))

        if let port = dnsServer?.port {
            do {
                try await bindDNS(port: port)
            } catch {
                warnings.append("The DNS server did not start again for .\(tld). Run: nexus restart dns. \(ErrorText.plain(error))")
            }
        }

        await applySystemFiles()

        if let systemFilesProblem {
            warnings.append(systemFilesProblem)
        }

        let wildcards = sites.flatMap(\.aliases).filter { $0.hasPrefix("*.") }
        if HostName.usesHostsFile(tld), !wildcards.isEmpty {
            warnings.append("\(EnglishList.joined(wildcards)) \(wildcards.count == 1 ? "does" : "do") not work with .\(tld). \(HostName.hostsFileReason(tld)) Add each subdomain as an alias, for example blog.shop.\(tld).")
        }

        let renamed = resolvedSites(await stateStore.current()).map(\.site.host).first { $0.hasSuffix(".\(tld)") }
        let summary = renamed.map { "Every site has a new name, for example \($0). Change APP_URL in the .env file of each site too." }
            ?? "A new site gets a name that ends in .\(tld)."
        return (["The dev TLD is .\(tld) now. \(summary)"] + warnings).joined(separator: "\n")
    }
}

// The root CA and the certificates.
extension NexusEngine {
    private func trust() async throws -> String {
        let authority = certificateAuthority

        if authority.isTrusted() {
            return "The Nexus root CA is trusted already."
        }

        // The root exists before the password dialog opens. The actor answers other requests
        // while the dialog is open, and a certificate request must not make a second root.
        _ = try authority.root()
        try await Task.detached { try authority.trust() }.value

        guard authority.isTrusted() else {
            throw RuntimeError.unsupported("macOS saved the trust setting, but it does not trust the root CA of \(NexusVariant.current.name). Check \"\(LoginKeychainStore.label)\" in Keychain Access.")
        }

        return """
            Safari and Chrome trust the certificates of Nexus now.
            Firefox has its own certificate store. Import \(authority.rootCertificateFile.path(percentEncoded: false)) in Firefox: Settings > Privacy & Security > View Certificates > Authorities.
            """
    }

    private func rootCertificateInfo() -> RootCertificateInfo {
        let root = try? certificateAuthority.existingRoot()

        return RootCertificateInfo(
            trusted: root.map { certificateAuthority.isTrusted($0) } ?? false,
            validUntil: root?.certificate.notValidAfter,
            file: certificateAuthority.rootCertificateFile.path(percentEncoded: false)
        )
    }

    private func certificate(for hosts: [String]) throws -> String {
        let issued = try certificateAuthority.hostCertificate(for: hosts)
        var lines = [
            "Hosts:       \(issued.hosts.joined(separator: ", "))",
            "Certificate: \(issued.certificateFile.path(percentEncoded: false))",
            "Key:         \(issued.keyFile.path(percentEncoded: false))",
            "Valid until: \(issued.notValidAfter.formatted(date: .long, time: .omitted))",
        ]

        if !certificateAuthority.isTrusted() {
            lines.append("Browsers do not trust this certificate until you run: nexus trust")
        }

        return lines.joined(separator: "\n")
    }
}

// Removing Nexus.
extension NexusEngine {
    // Stops at the first step that fails. A connected own domain goes first, because Nexus has no
    // way to remove its tunnel and its records later (owner, contract 4h question 5). Then the
    // system files go. So nothing else has changed yet when the helper does not answer. The helper
    // stays registered while its files exist. A resolver file of an old dev TLD goes too.
    private func uninstall() async throws -> String {
        uninstalling = true
        helperRetry?.cancel()

        var removal: OwnDomainRemoval?
        let ownDomain = await stateStore.current().ownDomain?.domain

        if let ownDomain {
            do {
                removal = try await disconnectOwnDomain()
            } catch {
                uninstalling = false
                throw RuntimeError.unsupported(ShareText.OwnDomain.uninstallStopped(ownDomain, reason: ErrorText.plain(error)))
            }
        }

        await systemFilesQueue.last?.value

        let resolvers = systemFiles.nexusResolvers
        let systemFileNames = resolvers.map { "/etc/resolver/\($0)" } + ["its /etc/hosts lines"]
        let removedFiles = EnglishList.joined(systemFileNames)

        if !resolvers.isEmpty || systemFiles.hasNexusHosts {
            do {
                for resolver in resolvers {
                    try await helper.send(.removeResolver(tld: resolver))
                }
                try await helper.send(.setHosts([]))
            } catch {
                uninstalling = false
                throw RuntimeError.unsupported("Nexus did not remove \(removedFiles), so it stopped the removal. Nothing else changed. \(ErrorText.plain(error))")
            }
        }

        let authority = certificateAuthority
        do {
            try await Task.detached { try authority.remove() }.value
        } catch {
            throw RuntimeError.unsupported("Nexus removed \(removedFiles), but not its root CA. Run nexus uninstall again. \(ErrorText.plain(error))")
        }

        await stopAllForGood(cause: "removal of Nexus")

        let unregister = unregister
        Task {
            try? await Task.sleep(for: .seconds(1))
            unregister()
        }

        let domainItems = ownDomain.map { [ShareText.OwnDomain.uninstallItem($0)] } ?? []
        let domainLines = ownDomain == nil ? [] : [ShareText.OwnDomain.removeKey] + ShareText.OwnDomain.keptLines(records: removal?.keptRecords ?? [], tunnel: removal?.keptTunnel)

        return ([
            "Nexus removed \(EnglishList.joined(systemFileNames + domainItems + ["its root CA", "its background services"])).",
            "The packages and the databases stay in \(paths.root.path(percentEncoded: false)). Remove that folder to remove them too.",
        ] + domainLines).joined(separator: "\n")
    }
}
