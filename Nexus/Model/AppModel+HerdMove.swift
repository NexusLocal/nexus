import AppKit
import NexusCore
import NexusIPC
import NexusSupervisor

// One move from Herd. The texts come from the plan and the choices at the start, because the plan
// can change while the move runs.
struct HerdMoveRun: Equatable {
    let request: HerdMoveRequest
    let summary: String
    let movedText: String
    let tld: String
    var result: HerdMoveResult?
    var started = Date.now
    // The notes of the run, from notes.json next to its report. The Done sheet and the sheet of a
    // stopped move list them.
    var notes: [String] = []
}

enum HerdMoveResult: Equatable {
    case done(String)
    case failed(String)
    case stopped(String)
}

// The choices of the user in the sheet "Move from Herd". A switch that is off adds the id of its
// item to skipped. A popup keeps the chosen line by the id of its item.
struct HerdMoveChoices: Equatable {
    var skipped: Set<String> = []
    var php: [String: String] = [:]
    var databaseLines: [String: String] = [:]
    // Local: the switch "New sites get .local". Nil keeps the default of the plan.
    var devTLD: Bool?
    // The databases that Nexus has already and that the user chose to replace (decision 2 of
    // group 12). Keep is the default.
    var replaced: Set<String> = []

    // The items that are off by default start in skipped, for example shop_testing.
    init(plan: HerdMovePlan? = nil) {
        skipped = Set(plan?.databases.filter(\.isOffByDefault).map(\.id) ?? [])
    }

    func usesDevTLD(_ plan: HerdMovePlan) -> Bool {
        guard let item = plan.devTLD else {
            return false
        }

        return devTLD ?? item.isOnByDefault
    }

    // One switch can stand for more items, for example the php.ini lines of each PHP version.
    func isOn(_ ids: [String]) -> Bool {
        !ids.allSatisfy(skipped.contains)
    }

    mutating func set(_ ids: [String], on: Bool) {
        if on {
            skipped.subtract(ids)
        } else {
            skipped.formUnion(ids)
        }
    }

    func phpLine(of site: HerdMovePlan.SiteItem) -> String? {
        php[site.id] ?? site.php
    }

    func line(of database: HerdMovePlan.DatabaseItem) -> String? {
        databaseLines[database.id] ?? database.line
    }

    func sites(of plan: HerdMovePlan) -> [HerdMovePlan.SiteItem] {
        plan.sites.filter { isOn([$0.id]) }
    }

    func databases(of plan: HerdMovePlan) -> [HerdMovePlan.DatabaseItem] {
        plan.databases.filter { isOn([$0.id]) }
    }

    func redis(of plan: HerdMovePlan) -> [HerdMovePlan.RedisItem] {
        plan.redis.filter { isOn([$0.id]) }
    }

    // A plan that finishes a stopped move has only files.
    func movesItems(of plan: HerdMovePlan) -> Bool {
        !sites(of: plan).isEmpty || !databases(of: plan).isEmpty || !redis(of: plan).isEmpty || (plan.isFinish && movesSettings(of: plan))
    }

    func movesSettings(of plan: HerdMovePlan) -> Bool {
        let ownLines = isOn([HerdMovePlan.ownLinesID]) && sites(of: plan).contains { !$0.ownLines.isEmpty }
        let ids = (plan.ini.map(\.id) + plan.envFiles.map(\.id) + plan.files.map(\.id)).filter { isOn([$0]) }

        return ownLines || !ids.isEmpty
    }

    func request(for plan: HerdMovePlan) -> HerdMoveRequest {
        let replacedIDs = plan.databases.filter { replaced.contains($0.id) && $0.exists(on: line(of: $0)) }.map(\.id)
        let includedIDs = plan.databases.filter { $0.isOffByDefault && isOn([$0.id]) }.map(\.id)

        return HerdMoveRequest(
            skipped: skipped.sorted(),
            php: php.filter { id, line in plan.sites.first { $0.id == id }?.php != line },
            databaseLines: databaseLines.filter { id, line in plan.databases.first { $0.id == id }?.line != line },
            useDevTLD: plan.devTLD == nil ? nil : devTLD,
            replaced: replacedIDs.isEmpty ? nil : replacedIDs,
            included: includedIDs.isEmpty ? nil : includedIDs
        )
    }

    // Local: a site and its database have one switch.
    func localDatabase(of site: HerdMovePlan.SiteItem, in plan: HerdMovePlan) -> HerdMovePlan.DatabaseItem? {
        plan.databases.first { $0.sites.contains(site.hosts[0]) }
    }

    // "6 sites, 3 databases and your settings". Only the items that are on count.
    func summary(of plan: HerdMovePlan, settings: String) -> String {
        let sites = sites(of: plan).count
        let databases = databases(of: plan).count
        var parts: [String] = []

        if sites > 0 {
            parts.append(Count.text(sites, "site"))
        }

        if databases > 0 {
            parts.append(plan.source == .local && databases == sites ? "their databases" : Count.text(databases, "database"))
        }

        if movesSettings(of: plan) {
            parts.append(settings)
        }

        return EnglishList.joined(parts)
    }

    // The packages follow the switches and the popups, as in the plan of nexusd. isMissing says
    // that Nexus does not have that version line yet.
    func packages(of plan: HerdMovePlan, isMissing: (String, String) -> Bool, bytes: (String, String) -> Int64?) -> [HerdMovePlan.Package] {
        var needed: [(name: String, line: String, reasons: [String])] = []

        func need(_ name: String, _ line: String?, for reason: String) {
            guard let line, isMissing(name, line) else {
                return
            }

            if let index = needed.firstIndex(where: { $0.name == name && $0.line == line }) {
                needed[index].reasons.append(reason)
                return
            }

            needed.append((name, line, [reason]))
        }

        for site in sites(of: plan) where site.kind == .php {
            need("php", phpLine(of: site), for: site.hosts[0])
        }

        for database in databases(of: plan) {
            let name = database.sites.first.map { plan.source == .local ? $0 : database.name } ?? database.name
            need(database.kind, line(of: database), for: name)

            if let reader = database.readerLine, reader != line(of: database) {
                need(database.kind, reader, for: "the data of \(name)")
            }
        }

        for server in redis(of: plan) {
            need("redis", server.line, for: "the Redis keys")
        }

        let apache = sites(of: plan).filter { $0.server == .apache }.map { $0.hosts[0] }

        if !apache.isEmpty, let package = plan.packages.first(where: { $0.name == "httpd" }) {
            need("httpd", package.line, for: EnglishList.joined(apache))
        }

        if !sites(of: plan).isEmpty, isOn([HerdMovePlan.httpsID]), let package = plan.packages.first(where: { $0.name == "wp-cli" }) {
            need("wp-cli", package.line, for: "the URLs")
        }

        return needed.map { package in
            let reason = plan.source == .local && package.reasons.count > 3 ? "\(package.reasons.count) sites" : package.reasons.joined(separator: ", ")
            return HerdMovePlan.Package(name: package.name, line: package.line, reason: "for \(reason)", bytes: bytes(package.name, package.line))
        }
    }
}

// The move from Herd or Valet (group 9, docs/group9-herd.md). The Overview shows a notice while the
// app has sites that did not move. The first run opens the sheet when it ends. nexusd reads the
// files of the app and runs the move as a task with steps. The request answers only at the end of
// the move.
extension AppModel {
    static let herdFolder = HerdReader.folder(home: FileManager.default.homeDirectoryForCurrentUser)
    private static let loginItemsSettings = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")

    static func configFile(of source: MoveSource) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser

        switch source {
        case .herd: return herdFolder.appending(path: "config/valet/config.json")
        case .valet: return ValetReader.folder(home: home).appending(path: "config.json")
        case .local: return LocalReader.sitesFile(home: home)
        }
    }

    static func bundleIdentifier(of source: MoveSource) -> String? {
        switch source {
        case .herd: HerdReader.bundleIdentifier
        case .valet: nil
        case .local: LocalReader.bundleIdentifier
        }
    }

    // Herd and Valet have one root certificate. Local has one certificate for each site, and the
    // plan names the ones that macOS trusts.
    func certificates(of source: MoveSource) -> [URL] {
        switch source {
        case .herd: [Self.herdFolder.appending(path: "config/valet/CA/LaravelValetCASelfSigned.pem")]
        case .valet: [ValetReader.certificate(home: FileManager.default.homeDirectoryForCurrentUser)]
        case .local: (herdMovePlan?.certificates ?? []).map { URL(filePath: $0) }
        }
    }

    static func loadHiddenMoveNotices() -> Set<String> {
        var hidden = Set(UserDefaults.standard.stringArray(forKey: AppPreference.hiddenMoveNotices) ?? [])

        if UserDefaults.standard.bool(forKey: AppPreference.hiddenHerdMoveNotice) {
            hidden.formUnion([MoveSource.herd.rawValue, MoveSource.valet.rawValue])
        }

        return hidden
    }

    var hiddenHerdMoveNotice: Bool {
        hiddenMoveNotices.contains(moveSource.rawValue)
    }

    // The plan of nexusd knows which app has the sites. Before the plan, Herd comes first.
    var moveSource: MoveSource {
        herdMovePlan?.source ?? foundMoveSource ?? .herd
    }

    // An app without config.json has no sites, and nexusd then has no plan. An activation reads the
    // plan only for the notice, and at most once a minute.
    func findHerd() {
        let source = MoveSource.allCases.first { FileManager.default.fileExists(atPath: Self.configFile(of: $0).path(percentEncoded: false)) }
        let found = source != nil

        if found != herdFound {
            herdFound = found
        }

        if source != foundMoveSource {
            foundMoveSource = source
        }

        guard found, wantsHerdMoveNotice else {
            return
        }

        Task {
            await loadHerdMovePlan(reusingWithin: 60)
        }
    }

    // The sheet reads the plan each time it opens, because a package or a site can be new.
    func loadHerdMovePlan(reusingWithin seconds: TimeInterval = 0) async {
        guard isLive, herdFound, !loadingHerdMovePlan else {
            return
        }

        if let loaded = herdMovePlanLoaded, Date.now.timeIntervalSince(loaded) < seconds {
            return
        }

        loadingHerdMovePlan = true

        switch await outcome(of: .herdMovePlan) {
        case .answer(.herdMovePlan(let plan)):
            herdMovePlan = plan
            herdMovePlanProblem = nil
            herdMovePlanLoaded = .now
        case .failure(let message):
            herdMovePlanProblem = message
        default:
            break
        }

        loadingHerdMovePlan = false
    }

    private var wantsHerdMoveNotice: Bool {
        !hiddenHerdMoveNotice && herdMovedText == nil && herdMoveRun == nil
    }

    // A move from the command line has a task, but no run of this app.
    var liveHerdMoveTask: TaskInfo? {
        tasks.first { $0.work == .moveFromHerd }
    }

    var showsHerdMoveNotice: Bool {
        guard herdFound, wantsHerdMoveNotice, liveHerdMoveTask == nil, let plan = herdMovePlan else {
            return false
        }

        return !plan.isEmpty
    }

    // Each site of the app is in Nexus, for example after nexus import herd in Terminal.
    var herdSitesMoved: Bool {
        herdMovePlan.map { $0.isEmpty && !$0.inNexus.isEmpty } == true
    }

    var herdMoveNoticeText: String {
        guard let plan = herdMovePlan else {
            return ""
        }

        if plan.source == .local {
            return "Nexus found \(Count.text(plan.sites.count, "WordPress site")) in Local. Nexus copies their databases and serves each site from its folder. Local and its files stay as they are."
        }

        if plan.isFinish {
            let files = (plan.envFiles.isEmpty ? [] : [Count.text(plan.envFiles.count, ".env file")]) + plan.files.map { HerdMoveText.shortPath($0.path) }
            let count = plan.envFiles.count + plan.files.count
            return "Each site of \(plan.source.name) is in Nexus. \(EnglishList.joined(files)) still \(count == 1 ? "points" : "point") to \(plan.source.name)."
        }

        var parts = [Count.text(plan.sites.count, "site")]

        if !plan.databases.isEmpty {
            parts.append(Count.text(plan.databases.count, "database"))
        }

        if !plan.ini.isEmpty {
            parts.append("your PHP settings")
        }

        return "Nexus found \(EnglishList.joined(parts)) in \(plan.source.name). Nexus copies them to Nexus. \(plan.source.name) and its files stay as they are."
    }

    func hideHerdMoveNotice() {
        hiddenMoveNotices.insert(moveSource.rawValue)
        UserDefaults.standard.set(hiddenMoveNotices.sorted(), forKey: AppPreference.hiddenMoveNotices)
    }

    func hideHerdMoved() {
        herdMovedText = nil
        UserDefaults.standard.removeObject(forKey: AppPreference.herdMovedText)
    }

    // The first run ends with the sheet when Herd or Valet has sites (owner, 2026-11-24).
    func openHerdMoveAfterFirstRun() {
        guard herdFound else {
            return
        }

        Task {
            await loadHerdMovePlan()

            guard let plan = herdMovePlan, !plan.isEmpty, sheet == nil else {
                return
            }

            sheet = .moveFromHerd
        }
    }

    func startHerdMove(plan: HerdMovePlan, choices: HerdMoveChoices) {
        let settings = choices.isOn(plan.ini.map(\.id)) && !plan.ini.isEmpty ? "your PHP settings" : "your settings"
        let moved = choices.summary(of: plan, settings: settings)
        let verb = !moved.contains(" and ") && moved.hasPrefix("1 ") ? "is" : "are"

        herdMoveRun = HerdMoveRun(
            request: choices.request(for: plan),
            summary: choices.summary(of: plan, settings: "your settings"),
            movedText: "\(moved) \(verb) in Nexus now. Nexus kept a copy of each file that it changed.",
            tld: plan.tld
        )
        herdMoveTask = nil
        runHerdMove()
    }

    func tryHerdMoveAgain() {
        herdMoveRun?.result = nil
        herdMoveRun?.started = .now
        herdMoveRun?.notes = []
        herdMoveTask = nil
        runHerdMove()
    }

    private func runHerdMove() {
        guard let request = herdMoveRun?.request else {
            return
        }

        guard isLive else {
            showSampleHerdMove("progress")
            return
        }

        Task {
            switch await outcome(of: .moveFromHerd(request)) {
            case .answer(.done(let message)):
                finishHerdMove(with: .done(message))
            case .answer(.stopped(let message)):
                finishHerdMove(with: .stopped(message))
            case .failure(let message):
                finishHerdMove(with: .failed(message))
            case .portInUse(let conflict):
                finishHerdMove(with: .failed(conflict.description))
            default:
                finishHerdMove(with: .failed("nexusd gave no answer. The report of the move is in \(shortPath(NexusPaths.standard.moves))."))
            }
        }
    }

    // The sheet opens again at the end, so the user sees it. Another sheet that is open stays.
    private func finishHerdMove(with result: HerdMoveResult) {
        herdMoveRun?.result = result
        herdMoveRun?.notes = herdMoveRun.map { newestHerdMoveNotes(since: $0.started) } ?? []

        if case .done = result, let text = herdMoveRun?.movedText {
            herdMovedText = text
            UserDefaults.standard.set(text, forKey: AppPreference.herdMovedText)
            hideHerdMoveNotice()
            hideWebServerNotice(of: [moveSource.name])
        }

        if sheet == nil {
            sheet = .moveFromHerd
        }
    }

    func endHerdMove() {
        herdMoveRun = nil
        sheet = nil
    }

    func keepHerdMoveTask(from list: TaskList) {
        guard let task = list.tasks.first(where: { $0.work == .moveFromHerd }), task != herdMoveTask else {
            return
        }

        herdMoveTask = task
    }

    // The last event of the task can still show the step that ran at the end.
    func endedHerdMoveSteps(_ result: HerdMoveResult) -> [TaskStep] {
        (herdMoveTask?.steps ?? []).map { step in
            var step = step

            if case .done = result, step.state != .failed {
                step.state = .done
            } else if step.state == .running {
                step.state = .failed
            }

            return step
        }
    }

    // Local asks a question before it quits when sites run. The user answers it in Local.
    func quitHerd() {
        guard let identifier = Self.bundleIdentifier(of: moveSource) else {
            return
        }

        for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) {
            app.terminate()
        }
    }

    // Before a move, the notice of the move and the notice of the other web servers name Herd. So
    // the warning shows only after a move from Herd, and each such move leaves a report folder.
    var herdRunsAgainPorts: [Int] {
        guard !herdPorts.isEmpty, isLive else {
            return herdPorts
        }

        return herdMoveReportExists ? herdPorts : []
    }

    // After a quit that worked, the same ports from nexusd are its older check. A Herd that runs
    // again gives them back.
    func receiveHerdPorts(_ ports: [Int]) {
        let quitHerdHeldThem = ports == herdQuitPorts && NSRunningApplication.runningApplications(withBundleIdentifier: HerdReader.bundleIdentifier).isEmpty
        let shown = quitHerdHeldThem ? [] : ports

        if ports.isEmpty {
            herdQuitPorts = nil
        }

        guard shown != herdPorts else {
            return
        }

        if !shown.isEmpty, isLive {
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: NexusPaths.standard.moves.path(percentEncoded: false))) ?? []
            herdMoveReportExists = folders.contains { $0.hasPrefix("\(MoveSource.herd.rawValue)-") }
        }

        herdPorts = shown
    }

    // "Herd listens on ports 80, 443 and 3306 of 127.0.0.1. So macOS gives the requests for .test
    // and the database connections to Herd, not to Nexus."
    var herdRunsAgainText: String {
        let ports = herdRunsAgainPorts
        let webPorts = ports.filter([OtherWebServers.webPorts.http, OtherWebServers.webPorts.https].contains)
        let reaches = [webPorts.isEmpty ? nil : "the requests for .\(settings.tld)", ports.count > webPorts.count ? "the database connections" : nil].compactMap { $0 }

        return "Herd listens on \(ports.count == 1 ? "port" : "ports") \(EnglishList.joined(ports.map(String.init))) of 127.0.0.1. So macOS gives \(EnglishList.joined(reaches)) to Herd, not to Nexus. Quit Herd and turn it off in Login Items."
    }

    // Herd asks no question before it quits. A quit that works hides the warning at once. Else the
    // check of nexusd hides it within a minute.
    func quitHerdThatRunsAgain() async {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: HerdReader.bundleIdentifier)
        quittingHerd = true
        defer { quittingHerd = false }

        for app in apps {
            app.terminate()
        }

        for _ in 0..<60 where apps.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(500))
        }

        if apps.allSatisfy(\.isTerminated) {
            herdQuitPorts = herdPorts
            herdPorts = []
        }
    }

    func openLoginItems() {
        if let url = Self.loginItemsSettings {
            NSWorkspace.shared.open(url)
        }
    }

    // The folder of each move has the app, the date and the time in its name, for example
    // valet-2026-11-25-101500. So the last date is the newest.
    var newestHerdReport: URL? {
        let folders = (try? FileManager.default.contentsOfDirectory(at: NexusPaths.standard.moves, includingPropertiesForKeys: nil)) ?? []
        let dated = folders.compactMap { folder -> (date: String, folder: URL)? in
            let name = folder.lastPathComponent
            let source = MoveSource.allCases.first { name.hasPrefix("\($0.rawValue)-") }
            return source.map { (String(name.dropFirst($0.rawValue.count + 1)), folder) }
        }
        let report = dated.max { $0.date < $1.date }?.folder.appending(path: "report.md")

        return report.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil }
    }

    // A move that failed before its report folder has no notes. So an older report does not count.
    func newestHerdMoveNotes(since start: Date) -> [String] {
        guard let folder = newestHerdReport?.deletingLastPathComponent(),
              let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
              created >= start.addingTimeInterval(-1),
              let data = try? Data(contentsOf: folder.appending(path: "notes.json")) else {
            return []
        }

        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    func showHerdReport() {
        guard let report = newestHerdReport else {
            NSWorkspace.shared.open(NexusPaths.standard.moves)
            return
        }

        NSWorkspace.shared.open(report)
    }

    // The sample data shows the banner of the design also on a Mac without Herd or Valet.
    var hasHerdCertificate: Bool {
        let certificates = certificates(of: moveSource)
        return (!isLive && !certificates.isEmpty) || certificates.contains { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    // Herd 2 trusts its certificate for this user only. Valet trusts its certificate for each user
    // of this Mac, in the System keychain (-d). macOS asks for the password in both cases. The answer
    // is the reason of a failure, in plain words.
    func removeHerdCertificateTrust() async -> String? {
        guard isLive else {
            return nil
        }

        let source = moveSource

        if source == .local {
            return await removeLocalCertificates()
        }

        let domain = source == .valet ? ["-d"] : []
        let command = Command(executable: URL(filePath: "/usr/bin/security"), arguments: ["remove-trusted-cert"] + domain + (certificates(of: source).first.map { [$0.path(percentEncoded: false)] } ?? []))

        do {
            try await CommandRunner.run(command)
            return nil
        } catch {
            let reason = ErrorText.plain(error)

            if reason.localizedCaseInsensitiveContains("cancel") {
                return "You canceled the password question. So macOS still trusts the \(source.name) certificate."
            }

            return "macOS did not remove the trust of the \(source.name) certificate. \(reason)"
        }
    }

    // Local trusts each certificate for each user of this Mac with security add-trusted-cert -d, as
    // Valet does. macOS asks for the password of each change of the trust settings, also for root
    // (seen in the VM, 2026-11-26). So the command runs as the user, once for each certificate.
    private func removeLocalCertificates() async -> String? {
        for file in certificates(of: .local) {
            let command = Command(executable: URL(filePath: "/usr/bin/security"), arguments: ["remove-trusted-cert", "-d", file.path(percentEncoded: false)])

            do {
                try await CommandRunner.run(command)
            } catch {
                let reason = ErrorText.plain(error)

                if reason.localizedCaseInsensitiveContains("cancel") {
                    return "You canceled the password question. So macOS still trusts the Local certificate of \(file.deletingPathExtension().lastPathComponent)."
                }

                return "macOS did not remove the trust of the Local certificate of \(file.deletingPathExtension().lastPathComponent). \(reason)"
            }
        }

        return nil
    }
}

// The plan of the design for --sample: the test Mac of docs/group9-herd.md. --herd-move states adds
// the cases of "Sheet Move From Herd · States". Valet parks ~/Sites and writes no shell lines.
extension AppModel {
    static func sampleHerdMovePlan(states: Bool = false, source: MoveSource = .herd) -> HerdMovePlan {
        let home = NSHomeDirectory()
        let parked = "\(home)/\(source == .herd ? "Herd" : "Sites")"
        let account = DatabaseAccount(user: "root", password: "")
        let mb: (Double) -> Int64 = { Int64($0 * 1_000_000) }
        let phpLines = ["8.2", "8.3", "8.4", "8.5"]
        var sites = [
            HerdMovePlan.SiteItem(hosts: ["shop.test"], folder: "\(parked)/shop", kind: .php, herdPHP: "8.5", php: "8.5", phpChoices: phpLines, parkedIn: parked, projectType: .laravel),
            HerdMovePlan.SiteItem(hosts: ["blog.test"], folder: "\(parked)/blog", kind: .php, herdPHP: "8.5", php: "8.5", phpChoices: phpLines, parkedIn: parked, projectType: .laravel),
            HerdMovePlan.SiteItem(hosts: ["news.test"], folder: "\(parked)/news", kind: .php, herdPHP: "8.5", php: "8.5", phpChoices: phpLines, parkedIn: parked, projectType: .wordpress),
            HerdMovePlan.SiteItem(hosts: ["api.test", "api-v2.test"], folder: "\(home)/Code/api-server", kind: .php, herdPHP: "8.3", php: "8.3", phpChoices: phpLines, ownLines: ["add_header Access-Control-Allow-Origin *;"]),
            HerdMovePlan.SiteItem(hosts: ["legacy.test"], folder: "\(home)/Code/legacy-app", kind: .php, herdPHP: "8.1", php: "8.2", phpChoices: phpLines),
            HerdMovePlan.SiteItem(hosts: ["admin.test"], folder: "", kind: .proxy, herdPHP: nil, php: nil, phpChoices: [], address: "127.0.0.1:3000"),
        ]
        var databases = [
            HerdMovePlan.DatabaseItem(name: "shop", kind: "mysql", version: "8.4.7", port: 3306, account: account, line: "8.4", lineChoices: ["8.4", "9.7"], bytes: mb(1.2), sites: ["shop.test"]),
            HerdMovePlan.DatabaseItem(name: "news", kind: "mysql", version: "8.4.7", port: 3306, account: account, line: "8.4", lineChoices: ["8.4", "9.7"], bytes: mb(0.9), sites: ["news.test"]),
            HerdMovePlan.DatabaseItem(name: "blog", kind: "postgresql", version: "17.7", port: 5432, account: account, line: "17", lineChoices: ["17", "18"], bytes: mb(0.4), sites: ["blog.test"]),
        ]
        var redis = [HerdMovePlan.RedisItem(port: 6379, password: nil, valkey: false, version: "8.2.3", keys: 3, line: "8.2", sites: ["shop.test"])]
        var notes = ["legacy.test uses PHP 8.1. Nexus has PHP 8.2 and newer, so the site gets PHP 8.2."]

        if states {
            sites.append(HerdMovePlan.SiteItem(hosts: ["next.test"], folder: "\(parked)/next", kind: .php, herdPHP: "8.6", php: "8.5", phpChoices: phpLines, parkedIn: parked, projectType: .laravel))
            databases.append(HerdMovePlan.DatabaseItem(name: "crm", kind: "mysql", version: "9.4.0", port: 3307, account: account, line: "9.7", lineChoices: ["9.7"], bytes: mb(2.1), sites: ["next.test"]))
            databases.append(HerdMovePlan.DatabaseItem(name: "mytp", kind: "mysql", version: "8.4.7", port: 3306, account: account, line: "8.4", lineChoices: ["8.4", "9.7"], bytes: mb(1.2), sites: ["next.test"], existingLines: ["8.4"]))
            databases.append(HerdMovePlan.DatabaseItem(name: "shop_postal", kind: "mysql", version: "8.4.7", port: 3306, account: account, line: "8.4", lineChoices: ["8.4", "9.7"], bytes: mb(0.4), sites: ["shop.test"]))
            databases.append(HerdMovePlan.DatabaseItem(name: "shop_testing", kind: "mysql", version: "8.4.7", port: 3306, account: account, line: "8.4", lineChoices: ["8.4", "9.7"], bytes: mb(0.2), sites: ["shop.test"], unused: true))
            redis.append(HerdMovePlan.RedisItem(port: 6380, password: nil, valkey: true, version: "8.1.1", keys: 12, line: "8.2", sites: ["next.test"]))
            notes.append("next.test uses PHP 8.6. Nexus has no PHP 8.6 yet, so the site gets PHP 8.5 until then.")
        }

        let iniLines = source == .herd ? ["memory_limit=512M", "upload_max_filesize=64M", "max_execution_time=123"] : ["max_execution_time=123", "memory_limit=512M", "upload_max_filesize=512M", "post_max_size=512M"]
        let files = [
            HerdMovePlan.FileItem(path: "\(home)/.zshrc", kind: .shell, lines: ["# Herd injected PHP binary.", "export PATH=\"\(home)/Library/Application Support/Herd/bin/\":$PATH", "# Herd injected NVM configuration", "export NVM_DIR=\"\(home)/Library/Application Support/Herd/config/nvm\""]),
            HerdMovePlan.FileItem(path: "\(home)/Herd/shop/.mcp.json", kind: .project, lines: ["\"command\": \"\(home)/Library/Application Support/Herd/bin/php85\","]),
        ]

        return HerdMovePlan(
            source: source,
            herdRuns: true,
            tld: "test",
            packages: [
                HerdMovePlan.Package(name: "php", line: "8.3", reason: "for api.test", bytes: mb(31)),
                HerdMovePlan.Package(name: "php", line: "8.2", reason: "for legacy.test", bytes: mb(30)),
                HerdMovePlan.Package(name: "postgresql", line: "17", reason: "for blog", bytes: mb(42)),
                HerdMovePlan.Package(name: "redis", line: "8.2", reason: "for the Redis keys", bytes: mb(9)),
            ],
            parked: [HerdMovePlan.ParkedFolder(folder: parked, php: "8.5")],
            sites: sites,
            databases: databases,
            redis: redis,
            ini: [HerdMovePlan.IniItem(herdPHP: "8.5", line: "8.5", lines: iniLines)],
            envFiles: [
                HerdMovePlan.EnvItem(host: "shop.test", file: "\(parked)/shop/.env"),
                HerdMovePlan.EnvItem(host: "blog.test", file: "\(parked)/blog/.env"),
            ],
            files: source == .herd ? files : [],
            notes: notes
        )
    }

    // "Sheet Move From Herd · Finish": each site is in Nexus, 13 .env files and ~/.zshrc are left.
    static func sampleFinishPlan(from plan: HerdMovePlan) -> HerdMovePlan {
        var finish = plan
        let hosts = plan.sites.map { $0.hosts[0] }
        finish.inNexus = hosts
        finish.packages = []
        finish.parked = []
        finish.sites = []
        finish.databases = []
        finish.redis = []
        finish.ini = []
        finish.notes = []
        finish.files = plan.files.filter { $0.kind == .shell }
        finish.envFiles = (1...13).map { HerdMovePlan.EnvItem(host: "site\($0).test", file: "\(NSHomeDirectory())/Herd/site\($0)/.env") }
        return finish
    }

    // The plan of "Sheet Move From Local" in nexus.pen: the VM local-golden of docs/group11-local.md.
    // states adds the cases of "· States": Nexus with sites, and blog.local with only local.sql.
    static func sampleLocalMovePlan(states: Bool = false) -> HerdMovePlan {
        let home = NSHomeDirectory()
        let account = DatabaseAccount(user: "root", password: "root")
        let mb: (Double) -> Int64 = { Int64($0 * 1_000_000) }
        let phpLines = ["8.2", "8.3", "8.4", "8.5", "8.6"]
        let folder: (String) -> String = { "\(home)/Local Sites/\($0)/app/public" }
        let sites = [
            HerdMovePlan.SiteItem(hosts: ["shop.local"], folder: folder("shop"), kind: .php, herdPHP: "8.2.29", php: "8.2", phpChoices: phpLines, projectType: .wordpress, ownLines: ["add_header X-Shop-Test \"moved\" always;"], server: .nginx),
            HerdMovePlan.SiteItem(hosts: ["blog.local"], folder: folder("blog"), kind: .php, herdPHP: "7.4.30", php: "8.2", phpChoices: phpLines, projectType: .wordpress, server: .apache),
            HerdMovePlan.SiteItem(hosts: ["legacy.local"], folder: folder("legacy"), kind: .php, herdPHP: "8.0.30", php: "8.2", phpChoices: phpLines, projectType: .wordpress, server: .nginx),
            HerdMovePlan.SiteItem(hosts: ["network.local"], folder: folder("network"), kind: .php, herdPHP: "8.2.29", php: "8.2", phpChoices: phpLines, projectType: .wordpress, server: .nginx, network: .subfolders),
            HerdMovePlan.SiteItem(hosts: ["subnet.local"], folder: folder("subnet"), kind: .php, herdPHP: "8.3.30", php: "8.3", phpChoices: phpLines, projectType: .wordpress, server: .nginx, network: .subdomains),
            HerdMovePlan.SiteItem(hosts: ["secure.local"], folder: folder("secure"), kind: .php, herdPHP: "8.4.28", php: "8.4", phpChoices: phpLines, projectType: .wordpress, server: .nginx),
        ]
        let run = "\(home)/Library/Application Support/Local/run"
        let database: (String, String, Int, Double, Bool, String, [String]) -> HerdMovePlan.DatabaseItem = { host, version, port, size, runs, line, choices in
            let name = String(host.split(separator: ".")[0])
            let stoppedWithDump = states && host == "blog.local"
            return HerdMovePlan.DatabaseItem(name: "local", kind: "mysql", version: version, port: port, socket: "\(run)/\(name)/mysql/mysqld.sock", account: account, line: line, lineChoices: choices, bytes: mb(size), sites: [host], target: name, runs: runs, dataFolder: runs || stoppedWithDump ? nil : "\(run)/\(name)/mysql/data", readerLine: runs || stoppedWithDump ? nil : line, dump: "\(home)/Local Sites/\(name)/app/sql/local.sql", dumpDate: Date(timeIntervalSince1970: 1_795_724_760))
        }

        return HerdMovePlan(
            source: .local,
            herdRuns: true,
            tld: "local",
            packages: [
                HerdMovePlan.Package(name: "php", line: "8.2", reason: "for 4 sites", bytes: mb(30)),
                HerdMovePlan.Package(name: "php", line: "8.3", reason: "for subnet.local", bytes: mb(31)),
                HerdMovePlan.Package(name: "php", line: "8.4", reason: "for secure.local", bytes: mb(31)),
                HerdMovePlan.Package(name: "mysql", line: "8.0", reason: "for blog.local, legacy.local and subnet.local", bytes: mb(58)),
                HerdMovePlan.Package(name: "httpd", line: "2.4", reason: "for blog.local", bytes: mb(6)),
            ],
            sites: sites,
            databases: [
                database("shop.local", "8.4.0", 10003, 1.4, true, "8.4", ["8.4", "9.7"]),
                database("blog.local", "8.0.35", 10008, 0.9, false, "8.0", ["8.0", "8.4", "9.7"]),
                database("legacy.local", "5.7.28", 10013, 0.5, false, "8.0", ["8.0", "8.4", "9.7"]),
                database("network.local", "8.4.0", 10018, 0.8, false, "8.4", ["8.4", "9.7"]),
                database("subnet.local", "8.0.35", 10023, 0.8, false, "8.0", ["8.0", "8.4", "9.7"]),
                database("secure.local", "8.4.0", 10028, 0.6, false, "8.4", ["8.4", "9.7"]),
            ],
            ini: [HerdMovePlan.IniItem(herdPHP: "8.2", line: "8.2", lines: ["memory_limit = 512M", "max_input_vars = 5000"])],
            files: ["shop", "blog", "legacy", "network", "subnet", "secure"].map { HerdMovePlan.FileItem(path: "\(home)/Local Sites/\($0)/app/.envrc", kind: .envrc, lines: []) },
            notes: ["blog.local uses PHP 7.4. Nexus has PHP 8.2 and newer, so the site gets PHP 8.2."],
            wpConfigs: sites.map { HerdMovePlan.EnvItem(host: $0.hosts[0], file: "\($0.folder)/wp-config.php") },
            httpsSites: sites.map { $0.hosts[0] },
            devTLD: HerdMovePlan.DevTLDItem(tld: "local", nexusSites: states ? 12 : 0),
            certificates: ["\(home)/Library/Application Support/Local/run/router/nginx/certs/secure.local.crt"]
        )
    }

    // --herd-move review|states|finish|progress|quit-herd|done|done-notes|failed opens a state of the sheet. The steps
    // have the order of NexusEngine.herdMoveSteps.
    func showSampleHerdMove(_ state: String, source: MoveSource = .herd) {
        herdFound = true
        foundMoveSource = source
        herdMovePlan = source == .local ? Self.sampleLocalMovePlan(states: state == "states") : Self.sampleHerdMovePlan(states: state == "states", source: source)

        if state == "finish", let plan = herdMovePlan {
            herdMovePlan = Self.sampleFinishPlan(from: plan)
        }

        guard !["review", "states", "finish"].contains(state) else {
            herdMoveRun = nil
            return
        }

        if herdMoveRun == nil, let plan = herdMovePlan {
            herdMoveRun = HerdMoveRun(request: HerdMoveRequest(), summary: source == .local ? "6 sites, their databases and your settings" : "6 sites, 3 databases and your settings", movedText: "", tld: plan.tld)
        }

        let running = ["progress": 2, "quit-herd": 4, "failed": 0][state]
        let shell = source == .herd ? [("~/.zshrc and ~/Herd/shop/.mcp.json", 1)] : []
        let herdSteps = [("Install PHP 8.3, PHP 8.2, PostgreSQL 17 and Redis 8.2", 38), ("php.ini lines", 1), ("Databases: shop, news and blog", 9), ("Redis keys", 1), (source.stopStep, 14), ("Ports 80 and 443 and the domain .test", 2), ("Sites: 6", 2), ("nginx lines", 1), (".env of shop.test and blog.test", 1)] + shell + [("Open each site once", 3)]
        let localSteps = [("Install PHP 8.2, PHP 8.3, PHP 8.4, MySQL 8.0 and Apache", 41), ("php.ini lines", 1), ("Databases of 6 sites", 14), (source.stopStep, 12), ("Ports 80 and 443", 2), ("Sites: 6, with their names in /etc/hosts", 3), ("wp-config.php of 6 sites", 1), ("URLs to HTTPS", 6), ("nginx lines", 1), (".envrc files", 1), ("Open each site once", 3)]
        let plannedSteps = source == .local ? localSteps : herdSteps
        let titles = plannedSteps.map(\.0)
        let seconds = plannedSteps.map(\.1)
        let steps = titles.indices.map { index in
            guard let running else {
                return TaskStep(title: titles[index], state: .done, seconds: seconds[index])
            }

            if index < running {
                return TaskStep(title: titles[index], state: .done, seconds: seconds[index])
            }

            return TaskStep(title: titles[index], state: index == running ? .running : .waiting)
        }
        let log = ["== Databases: shop, news and blog", "$ nexus db copy shop --to mysql-8.4 --from-port 3306", "Copied 14 tables of shop.", "$ nexus db copy news --to mysql-8.4 --from-port 3306"]
        let task = TaskInfo(id: "move-from-herd", work: .moveFromHerd, started: .now, steps: steps, log: log, logFile: "\(NexusPaths.standard.moves.path(percentEncoded: false))/\(source.rawValue)-sample/move.log")

        herdMoveTask = task
        show(TaskList(tasks: running == nil || state == "failed" ? [] : [task]))

        switch state {
        case "done":
            herdMoveRun?.result = .done("Nexus moved 6 sites and 3 databases from \(source.name). The report is in ~/Library/Application Support/Nexus/moves/\(source.rawValue)-sample/report.md.")
        case "done-notes":
            herdMoveRun?.result = .done("Nexus moved 6 sites and 3 databases from \(source.name). The report has 2 notes about what did not move. The report is in ~/Library/Application Support/Nexus/moves/\(source.rawValue)-sample/report.md.")
            herdMoveRun?.notes = [
                "The .env of blog.test did not change: the configuration refused a test value. After you fix this, click Use Nexus… on the screen of blog.test.",
                "mysql-8.4 keeps its free port, because another program still uses port 3306 30 seconds after \(source.name) stopped. The .env files get that port.",
            ]
        case "failed":
            herdMoveRun?.result = .failed("Nexus could not download PostgreSQL 17. The connection to the download server ended.")
        default:
            herdMoveRun?.result = nil
        }
    }

    // --herd-notice move|moved|finish|runs-again shows a notice of the Overview.
    func showSampleHerdNotice(_ state: String, source: MoveSource = .herd) {
        herdFound = true
        foundMoveSource = source
        herdMovePlan = source == .local ? Self.sampleLocalMovePlan() : Self.sampleHerdMovePlan(source: source)
        hiddenMoveNotices.remove(source.rawValue)
        herdPorts = state == "runs-again" ? [80, 443, 3306] : []

        if state == "finish", let plan = herdMovePlan {
            herdMovePlan = Self.sampleFinishPlan(from: plan)
        }
        herdMovedText = state == "moved" ? (source == .local ? "6 sites and their databases are in Nexus now. Nexus kept a copy of each file that it changed." : "6 sites, 3 databases and your PHP settings are in Nexus now. Nexus kept a copy of each file that it changed.") : nil
    }
}
