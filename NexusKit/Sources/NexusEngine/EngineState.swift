import Foundation
import NexusCore
import NexusIPC
import NexusRuntime

public enum PortProfile: String, Codable, Sendable {
    case standard
    case development

    // While MAMP PRO still runs on the standard ports, the development profile keeps Nexus on
    // ports next to them.
    func defaultPort(_ standard: Int, variant: NexusVariant = .current) -> Int {
        switch self {
        case .standard: variant.port(standard)
        case .development: variant.port(standard < 1024 ? standard + 8000 : standard + 10000)
        }
    }
}

public struct EngineState: Codable, Sendable, Equatable {
    public var portProfile: PortProfile = .standard
    public var ports: [String: Int] = [:]
    // The instances that a move from Herd or Valet gave a free port, with their standard port. A
    // move that stops keeps them here. So the next move gives each one its standard port again.
    public var movedPorts: [String: Int] = [:]
    // The .env files and the shell files that a move from Herd or Valet must still change (decision
    // 4 of group 12). A move that stops keeps them here, and the next plan finishes them. An item
    // that the user turned off never comes here. Neither does a site that the user added by hand.
    public var openMoveItems = OpenMoveItems()
    public var enabledServices: Set<String> = []
    // The services that "Stop all services" stopped. "Start stopped services" starts only these
    // (D63). Until then, nexusd does not start them. A start or a stop of one service removes it.
    public var stoppedByStopAll: Set<String> = []
    public var manifestURL = Manifest.defaultURL
    // The time of the newest manifest that nexusd accepted. An older manifest installs nothing, so
    // nobody can bring back an old PHP with a known security problem (group 8, decision 5).
    public var newestManifest: Date?
    public var tld = NexusVariant.current.tld
    public var hosts: Set<String> = []
    public var sites: [Site] = []
    public var parked: [ParkedFolder] = []
    public var siteDefaults = SiteDefaults()
    public var siteLayout: [SiteLayoutEntry] = []
    public var lanAccess = false
    // A PHP version without an entry uses PHPConfig.defaultExtensions.
    public var phpExtensions: [String: Set<String>] = [:]
    // The custom php.ini lines of each PHP version (D60). PHP accepted them at the last change.
    public var phpCustomSettings: [String: [String]] = [:]
    public var apacheModules: Set<String>?
    public var nginxModules: Set<String> = []
    // The account of each database instance. An instance without an entry that already has its
    // data has root/root, because Nexus made it before the accounts could change (D35).
    public var databaseAccounts: [String: DatabaseAccount] = [:]
    public var newInstanceAccount = DatabaseAccount.newInstance
    // The worktrees and workspaces of each site, with the project folder of the site as the key.
    // A host can change. A site of a parked folder has no entry in sites.
    public var worktrees: [String: SiteWorktrees] = [:]
    public var databaseRemovals: [DatabaseRemoval] = []
    public var workspaceSettings = WorkspaceSettings()
    public var restorePointSettings = RestorePointSettings()
    // The port of the Node.js app in the main checkout of each site, with the key of its worktree
    // record (D67). nginx and the app read the same port, also after a restart of nexusd. A
    // workspace keeps its port in its record.
    public var appPorts: [String: Int] = [:]
    public var mailSettings = MailSettings()
    public var dumpSettings = DumpSettings()
    // 0.6.1 turns the four Catch switches of the dump viewer off one time for each user (owner,
    // 2026-11-16). Only a file of an older nexusd has no such key.
    public private(set) var dumpSwitchesTurnedOff = true
    // The last change of the URLs of each WordPress site, by its host (Phase 4, 3d).
    public var wordPressURLChanges: [String: WordPressURLChange] = [:]
    // The hosts that went back to their old mail settings. Nexus does not add the tag to their
    // .env by itself again, until "Send mail to Nexus" (owner, 2026-11-12).
    public var declinedMailTags: Set<String> = []
    // The keys that "Use Nexus" changed in the .env of each host. "Use the old mail settings"
    // leaves them as they are.
    public var useNexusKeys: [String: Set<String>] = [:]
    // The last notification about the old workspaces of each workspace record, with the key of the
    // record (owner, 2026-11-15). A restart of nexusd keeps it. So the next notification comes at
    // its time and not at once.
    public var oldWorkspaceNotices: [String: OldWorkspacesNoticeRecord] = [:]
    // The workspaces that nexusd removed by itself and that the app did not name in a notification
    // yet, with the key of their record (issue #23). A restart of nexusd keeps them.
    public var mergedRemovalNotices: [String: [String]] = [:]
    // Settings > Sites, Stop a dev server after (owner, 2026-11-15).
    public var devServerStop = DevServerStop.standard
    // The public links (group 4). An ended link stays until the next link of its host. So the app can
    // show the reason. shareDefaults holds Settings > Sharing. ownDomain is the domain of 4h.
    public var shares: [ShareRecord] = []
    public var shareDefaults = ShareOptions.standard
    public var ownDomain: OwnDomainRecord?

    public init() {}

    // A key that an older nexusd did not write gets its default. Without this, one new key
    // would make the whole file unreadable, and nexusd would start again with empty state.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = EngineState()

        portProfile = try container.decodeIfPresent(PortProfile.self, forKey: .portProfile) ?? defaults.portProfile
        ports = try container.decodeIfPresent([String: Int].self, forKey: .ports) ?? defaults.ports
        movedPorts = try container.decodeIfPresent([String: Int].self, forKey: .movedPorts) ?? defaults.movedPorts
        openMoveItems = (try? container.decodeIfPresent(OpenMoveItems.self, forKey: .openMoveItems)) ?? defaults.openMoveItems
        enabledServices = try container.decodeIfPresent(Set<String>.self, forKey: .enabledServices) ?? defaults.enabledServices
        stoppedByStopAll = try container.decodeIfPresent(Set<String>.self, forKey: .stoppedByStopAll) ?? defaults.stoppedByStopAll
        // A test build saved the address of the old manifest, which no longer changes. An older
        // nexusd saved the address of the manifest without a signature.
        let storedManifestURL = try container.decodeIfPresent(URL.self, forKey: .manifestURL) ?? defaults.manifestURL
        manifestURL = [Manifest.fixedReleaseURL, Manifest.unsignedURL].contains(storedManifestURL) ? defaults.manifestURL : storedManifestURL
        newestManifest = try container.decodeIfPresent(Date.self, forKey: .newestManifest)
        tld = try container.decodeIfPresent(String.self, forKey: .tld) ?? defaults.tld
        hosts = try container.decodeIfPresent(Set<String>.self, forKey: .hosts) ?? defaults.hosts
        sites = try container.decodeIfPresent([Site].self, forKey: .sites) ?? defaults.sites
        parked = try container.decodeIfPresent([ParkedFolder].self, forKey: .parked) ?? defaults.parked
        siteDefaults = try container.decodeIfPresent(SiteDefaults.self, forKey: .siteDefaults) ?? defaults.siteDefaults
        siteLayout = try container.decodeIfPresent([SiteLayoutEntry].self, forKey: .siteLayout) ?? defaults.siteLayout
        lanAccess = try container.decodeIfPresent(Bool.self, forKey: .lanAccess) ?? defaults.lanAccess
        phpExtensions = try container.decodeIfPresent([String: Set<String>].self, forKey: .phpExtensions) ?? defaults.phpExtensions
        phpCustomSettings = try container.decodeIfPresent([String: [String]].self, forKey: .phpCustomSettings) ?? defaults.phpCustomSettings
        apacheModules = try container.decodeIfPresent(Set<String>.self, forKey: .apacheModules)
        nginxModules = try container.decodeIfPresent(Set<String>.self, forKey: .nginxModules) ?? defaults.nginxModules
        databaseAccounts = try container.decodeIfPresent([String: DatabaseAccount].self, forKey: .databaseAccounts) ?? defaults.databaseAccounts
        newInstanceAccount = try container.decodeIfPresent(DatabaseAccount.self, forKey: .newInstanceAccount) ?? defaults.newInstanceAccount
        worktrees = try container.decodeIfPresent([String: SiteWorktrees].self, forKey: .worktrees) ?? defaults.worktrees
        // An entry from before part 8m names a database copy and no server, so Nexus cannot do it.
        // Such an entry must not make the whole file unreadable.
        databaseRemovals = (try? container.decodeIfPresent([DatabaseRemoval].self, forKey: .databaseRemovals)) ?? defaults.databaseRemovals
        // A settings group with a wrong value gets its defaults. It must not make the whole file
        // unreadable, because nexusd then starts without sites.
        workspaceSettings = (try? container.decodeIfPresent(WorkspaceSettings.self, forKey: .workspaceSettings)) ?? defaults.workspaceSettings
        restorePointSettings = (try? container.decodeIfPresent(RestorePointSettings.self, forKey: .restorePointSettings)) ?? defaults.restorePointSettings
        appPorts = try container.decodeIfPresent([String: Int].self, forKey: .appPorts) ?? defaults.appPorts
        mailSettings = (try? container.decodeIfPresent(MailSettings.self, forKey: .mailSettings)) ?? defaults.mailSettings
        dumpSettings = (try? container.decodeIfPresent(DumpSettings.self, forKey: .dumpSettings)) ?? defaults.dumpSettings

        if !container.contains(.dumpSwitchesTurnedOff) {
            dumpSettings = DumpSettings(pageMode: dumpSettings.pageMode, commands: dumpSettings.commands)
        }

        wordPressURLChanges = (try? container.decodeIfPresent([String: WordPressURLChange].self, forKey: .wordPressURLChanges)) ?? defaults.wordPressURLChanges
        declinedMailTags = try container.decodeIfPresent(Set<String>.self, forKey: .declinedMailTags) ?? defaults.declinedMailTags
        useNexusKeys = try container.decodeIfPresent([String: Set<String>].self, forKey: .useNexusKeys) ?? defaults.useNexusKeys
        oldWorkspaceNotices = (try? container.decodeIfPresent([String: OldWorkspacesNoticeRecord].self, forKey: .oldWorkspaceNotices)) ?? defaults.oldWorkspaceNotices
        mergedRemovalNotices = (try? container.decodeIfPresent([String: [String]].self, forKey: .mergedRemovalNotices)) ?? defaults.mergedRemovalNotices
        // An unknown number of minutes gives the default.
        devServerStop = (try? container.decodeIfPresent(DevServerStop.self, forKey: .devServerStop)) ?? defaults.devServerStop
        // A link or a domain with a value of a newer nexusd must not make the whole file unreadable.
        shares = (try? container.decodeIfPresent([ShareRecord].self, forKey: .shares)) ?? defaults.shares
        shareDefaults = (try? container.decodeIfPresent(ShareOptions.self, forKey: .shareDefaults)) ?? defaults.shareDefaults
        ownDomain = try? container.decodeIfPresent(OwnDomainRecord.self, forKey: .ownDomain)
    }
}

// envHosts holds the first host of each site. files holds the path of each shell file or project
// file.
public struct OpenMoveItems: Codable, Sendable, Equatable {
    public var envHosts: Set<String> = []
    public var files: Set<String> = []

    public init(envHosts: Set<String> = [], files: Set<String> = []) {
        self.envHosts = envHosts
        self.files = files
    }
}

// What a change of the worktrees did. removed holds the workspaces that went away, with the key of
// their record.
public struct WorktreeChange: Sendable, Equatable {
    public var changed = false
    public var removed: [String: [Workspace]] = [:]
    public var added: [String: [Workspace]] = [:]
}

// Keeps the state of nexusd in config/state.json: the port of each service and the services that
// start again when nexusd starts.
public actor EngineStateStore {
    private let file: URL
    private let backup: URL
    private(set) var state: EngineState

    public init(paths: NexusPaths) {
        file = paths.config.appending(path: "state.json")
        backup = paths.config.appending(path: "state.backup.json")
        state = Self.load(from: file, backup: backup) ?? EngineState()
    }

    public func current() -> EngineState {
        state
    }

    @discardableResult
    public func update<Result: Sendable>(_ change: (inout EngineState) -> Result) throws -> Result {
        let result = change(&state)
        try save()
        return result
    }

    // The change starts from the current worktrees. A run of git before this call takes time, and
    // a setup can change a record in that time.
    public func updateWorktrees(_ change: ([String: SiteWorktrees]) -> [String: SiteWorktrees]) throws -> WorktreeChange {
        let updated = change(state.worktrees)

        guard updated != state.worktrees else {
            return WorktreeChange()
        }

        let removed = Self.workspaces(in: state.worktrees, without: updated)
        let added = Self.workspaces(in: updated, without: state.worktrees)

        // The records go and the list of removals grows in one save. So a stop of nexusd loses no
        // clone. A removed site also ends its records, and git then still lists its worktrees. A
        // server needs a record to run, so its data goes to the trash as a dump.
        state.worktrees = updated
        let writesDump = state.workspaceSettings.dumpsBeforeRemoval
        state.databaseRemovals += removed.flatMap { site, workspaces in workspaces.flatMap { $0.databaseRemovals(site: site, writesDump: writesDump) } }
        try save()
        return WorktreeChange(changed: true, removed: removed, added: added)
    }

    private static func workspaces(in worktrees: [String: SiteWorktrees], without other: [String: SiteWorktrees]) -> [String: [Workspace]] {
        var found: [String: [Workspace]] = [:]

        for (key, record) in worktrees {
            let missing = record.workspaces.filter { workspace in
                other[key]?.workspaces.contains { $0.name == workspace.name } != true
            }

            if !missing.isEmpty {
                found[key] = missing
            }
        }

        return found
    }

    // A service keeps its port once it has one. A new service gets the default port of the
    // profile, or the next port that no other Nexus service uses.
    public func port(for service: String, standard: Int) throws -> Int {
        if let port = state.ports[service] {
            return port
        }

        let taken = Set(state.ports.values)
        var port = state.portProfile.defaultPort(standard)
        while taken.contains(port) {
            port += 1
        }

        try update { $0.ports[service] = port }
        return port
    }

    // A save with a rename waits until a clonefile of a large folder on the disk ends. During the
    // clone of a vendor/ that took 1 to 2.6 s, and a start of a workspace saves five times (issue
    // #25). A write in place took a few milliseconds. A stop of nexusd during that write would cut
    // the file off. So the backup gets the same bytes first, and a cut-off state.json gives the
    // backup at the next start.
    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)

        try data.write(to: backup)
        try data.write(to: file)
    }

    // An unreadable file is kept next to the new one, so the next save does not destroy the
    // ports and the services that it holds. A missing state.json gives a new state, also when the
    // backup is there.
    static func load(from file: URL, backup: URL) -> EngineState? {
        guard let data = try? Data(contentsOf: file) else {
            return nil
        }

        if let state = try? JSONDecoder().decode(EngineState.self, from: data) {
            return state
        }

        let copy = file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
        try? FileManager.default.copyItem(at: file, to: copy)

        guard let saved = try? Data(contentsOf: backup) else {
            return nil
        }

        return try? JSONDecoder().decode(EngineState.self, from: saved)
    }
}
