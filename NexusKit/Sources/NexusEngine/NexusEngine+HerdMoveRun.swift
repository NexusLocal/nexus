import Foundation
import NexusConfig
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSupervisor
import Synchronization

// The task of the move from Herd. Each step changes only Nexus and the files that the plan names.
// Each file gets a copy in the report folder before its change. The report tells how to go back.
final class HerdMoveRecord: Sendable {
    struct Values: Sendable {
        var lines: [String] = []
        var notes: [String] = []
        var copies: [(original: String, copy: String)] = []
        // The instances that got a free port, with their standard port.
        var movedPorts: [String: Int] = [:]
        // The hosts that Nexus could not add. The later steps leave them out.
        var skipped: Set<String> = []
        // The instance of each copied database, by the id of the plan item, and its name there.
        var copied: [String: String] = [:]
        var names: [String: String] = [:]
        var checks: [(host: String, result: String)] = []
    }

    private let values = Mutex(Values())

    var current: Values {
        values.withLock { $0 }
    }

    func update(_ change: (inout Values) -> Void) {
        values.withLock { change(&$0) }
    }

    func done(_ line: String) {
        update { $0.lines.append(line) }
    }

    func note(_ line: String) {
        update { $0.notes.append(line) }
    }
}

extension NexusEngine {
    struct HerdMoveStep: Sendable {
        let title: String
        let run: @Sendable () async throws -> Void
    }

    func moveFromHerd(_ request: HerdMoveRequest) async throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser

        if await herdMovePlan()?.source == .local {
            return try await moveFromLocal(request, home: home)
        }

        guard let found = Self.moveSetup(home: home) else {
            throw RuntimeError.unsupported("Nexus found no Herd or Valet on this Mac. Nexus changed nothing.")
        }

        let facts = await herdMoveFacts(setup: found.setup, source: found.source, home: home)
        let plan = HerdMovePlanner.applying(request, to: HerdMovePlanner.plan(setup: found.setup, facts: facts), facts: facts)
        let name = plan.source.name
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let report = paths.moves.appending(path: "\(plan.source.rawValue)-\(formatter.string(from: .now))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: report.appending(path: "copies"), withIntermediateDirectories: true)

        let log = report.appending(path: "move.log")
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let record = HerdMoveRecord()
        let movedEarlier = await stateStore.current().movedPorts
        record.update { $0.movedPorts = movedEarlier }
        let steps = herdMoveSteps(plan, replacing: Set(request.replaced ?? []), home: home, report: report, log: log, record: record)
        let progress = TaskProgress()
        progress.update { values in
            values.steps = steps.map { TaskStep(title: $0.title) }
            values.logFile = log
            values.secrets = plan.databases.map(\.account.password).filter { $0.count >= 6 } + plan.redis.compactMap(\.password)
        }

        // A move that stops leaves the rest of these items for the next plan (decision 4 of group 12).
        try? await stateStore.update { $0.openMoveItems = OpenMoveItems(envHosts: Set(plan.envFiles.map(\.host)), files: Set(plan.files.map(\.path))) }

        do {
            try await runTask(.moveFromHerd, id: Self.herdMoveTaskID, progress: progress, stopped: {
                "The move from \(name) stopped. \(name) still has your sites. The report is in \(report.path(percentEncoded: false))."
            }) { progress in
                for (index, step) in steps.enumerated() {
                    try Task.checkCancellation()
                    progress.start(step: index)
                    Self.appendLine("== \(step.title)", to: log)
                    try await step.run()
                }

                progress.finishSteps()
            }
        } catch {
            progress.failRunningStep()
            await herdMoveGiveBackPorts(plan.source, log: log, record: record)
            Self.writeHerdReport(plan: plan, record: record, failure: ErrorText.plain(error), home: home, to: report)
            throw error
        }

        try? await stateStore.update { $0.openMoveItems = OpenMoveItems() }
        Self.writeHerdReport(plan: plan, record: record, failure: nil, home: home, to: report)

        return Self.moveResult(plan: plan, record: record, report: report)
    }

    static func moveResult(plan: HerdMovePlan, record: HerdMoveRecord, report: URL) -> String {
        let values = record.current
        let sites = Count.text(plan.sites.count - values.skipped.count, "site")
        let databases = values.copied.isEmpty ? "" : " and \(Count.text(values.copied.count, "database"))"
        let notes = values.notes.isEmpty ? "" : " The report has \(Count.text(values.notes.count, "note")) about what did not move."
        let moved = plan.isFinish ? "Nexus finished the move from \(plan.source.name)." : "Nexus moved \(sites)\(databases) from \(plan.source.name)."

        return "\(moved)\(notes) The report is in \(report.appending(path: "report.md").path(percentEncoded: false))."
    }

    // A move that stops gives each moved instance its standard port again, when the other app no
    // longer uses that port. Else the instance keeps its free port, and the next move moves it back.
    func herdMoveGiveBackPorts(_ source: MoveSource, log: URL, record: HerdMoveRecord) async {
        for (id, standard) in record.current.movedPorts.sorted(by: { $0.key < $1.key }) {
            guard PortInspector.isFree(standard) else {
                let current = await stateStore.current().ports[id].map { " \($0)" } ?? " that Nexus chose"
                record.note("\(id) keeps port\(current), because port \(standard) is still in use, for example by \(source.name). The next move gives it port \(standard) again.")
                continue
            }

            do {
                try await herdMovePort(id, standard, keeping: nil, source: source, log: log, record: record)
                record.note("\(id) has port \(standard) again.")
            } catch {
                record.note("\(id) did not get port \(standard) again: \(ErrorText.plain(error)) Run: nexus port \(id) \(standard)")
            }
        }
    }

    // A running instance keeps its port until a restart. So the move restarts it, else the next
    // steps and each lookup use a port that nobody listens on. standard is the port to give back
    // later, or nil when port is the standard port.
    func herdMovePort(_ id: String, _ port: Int, keeping standard: Int?, source: MoveSource, log: URL, record: HerdMoveRecord) async throws {
        Self.appendLine("$ nexus port \(id) \(port)", to: log)
        Self.appendLine(try await setPort(id, port), to: log)
        record.update { $0.movedPorts[id] = standard }
        try await stateStore.update { $0.movedPorts[id] = standard }

        guard await supervisor.state(of: id)?.isActive == true else {
            return
        }

        Self.appendLine("$ nexus restart \(id)", to: log)
        Self.appendLine(try await restart(id, cause: "The move from \(source.name)"), to: log)
    }

    // A free port of this Mac that no service of Nexus holds. A stopped service keeps its port.
    func herdMoveFreePort(from start: Int) async -> Int {
        let taken = takenPorts(await stateStore.current())

        return (start..<(start + 200)).first { !taken.contains($0) && portIsFree($0) } ?? start
    }

    // Moves an instance from the standard port of the other app to a free port.
    func herdMoveAside(_ id: String, standard: Int, source: MoveSource, log: URL, record: HerdMoveRecord) async throws -> Int {
        let free = await herdMoveFreePort(from: standard + 10_000)
        try await herdMovePort(id, free, keeping: standard, source: source, log: log, record: record)

        return free
    }

    func herdMoveSteps(_ plan: HerdMovePlan, replacing replaced: Set<String> = [], home: URL, report: URL, log: URL, record: HerdMoveRecord) -> [HerdMoveStep] {
        var steps: [HerdMoveStep] = []

        if !plan.packages.isEmpty {
            steps.append(HerdMoveStep(title: "Install \(EnglishList.joined(plan.packages.map { Self.packageTitle($0.name, $0.line) }))") {
                for package in plan.packages {
                    try await self.herdMoveInstall(package.name, package.line, log: log)
                }
            })
        }

        if !plan.ini.isEmpty {
            steps.append(HerdMoveStep(title: "php.ini lines") {
                try await self.herdMoveIniLines(plan, log: log, record: record)
            })
        }

        if !plan.databases.isEmpty {
            steps.append(HerdMoveStep(title: "Databases: \(EnglishList.joined(plan.databases.map(\.name)))") {
                try await self.herdMoveDatabases(plan, replacing: replaced, log: log, record: record)
            })
        }

        if !plan.redis.isEmpty {
            steps.append(HerdMoveStep(title: "Redis keys") {
                try await self.herdMoveRedis(plan, log: log, record: record)
            })
        }

        steps.append(HerdMoveStep(title: plan.source.stopStep) {
            while Self.isRunning(plan.source) {
                try await Task.sleep(for: .seconds(1))
            }

            record.done("\(plan.source.name) stopped.")
        })

        steps.append(HerdMoveStep(title: "Ports 80 and 443 and the domain .\(plan.tld)") {
            try await self.herdMoveTakeOver(plan, log: log, record: record)
        })

        // A new site changes the configuration of nginx, and nginx can start only after the app
        // gave back ports 80 and 443. So the sites come after the app stopped.
        if !plan.sites.isEmpty {
            steps.append(HerdMoveStep(title: "Sites: \(plan.sites.count)") {
                try await self.herdMoveSites(plan, log: log, record: record)
            })
        }

        if plan.sites.contains(where: { !$0.ownLines.isEmpty }) {
            steps.append(HerdMoveStep(title: "nginx lines") {
                try await self.herdMoveSiteLines(plan, log: log, record: record)
            })
        }

        if !plan.envFiles.isEmpty {
            steps.append(HerdMoveStep(title: ".env of \(EnglishList.joined(plan.envFiles.map { $0.host }))") {
                try await self.herdMoveEnvFiles(plan, report: report, log: log, record: record)
            })
        }

        if !plan.files.isEmpty {
            steps.append(HerdMoveStep(title: EnglishList.joined(plan.files.map { Self.shortPath($0.path, home: home) })) {
                try await self.herdMoveFiles(plan, home: home, report: report, log: log, record: record)
            })
        }

        if !plan.sites.isEmpty {
            steps.append(HerdMoveStep(title: "Open each site once") {
                await self.herdMoveChecks(plan, log: log, record: record)
            })
        }

        return steps
    }

    static func packageTitle(_ name: String, _ line: String) -> String {
        HerdMoveText.packageTitle(name, line)
    }

    static func shortPath(_ path: String, home: URL) -> String {
        HerdMoveText.shortPath(path, home: home.path(percentEncoded: false))
    }

    static func appendLine(_ line: String, to log: URL) {
        guard let handle = try? FileHandle(forWritingTo: log) else {
            return
        }

        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    // MARK: The steps

    // The first run can still install the same package when the move starts. Then the move waits
    // for that install and does not start a second one.
    func herdMoveInstall(_ name: String, _ line: String, log: URL) async throws {
        guard await installer.installed(name: name, line: line) == nil else {
            Self.appendLine("\(Self.packageTitle(name, line)) is installed already.", to: log)
            return
        }

        Self.appendLine("$ nexus install \(name) \(line)", to: log)

        do {
            Self.appendLine(try await install(name: name, line: line), to: log)
        } catch {
            for _ in 0..<600 where await installer.installed(name: name, line: line) == nil {
                try await Task.sleep(for: .seconds(1))
            }

            guard await installer.installed(name: name, line: line) != nil else {
                throw error
            }

            Self.appendLine("\(Self.packageTitle(name, line)) is installed now.", to: log)
        }
    }

    func herdMoveSites(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async throws {
        let existing = Set(await stateStore.current().sites.flatMap(\.hosts))

        for folder in plan.parked {
            Self.appendLine("$ nexus park \(folder.folder) --php \(folder.php)", to: log)

            Self.appendLine(try await park(folder: folder.folder, php: folder.php, server: nil), to: log)
        }

        for site in plan.sites {
            let host = site.hosts[0]

            if site.parkedIn != nil {
                let parkedPHP = plan.parked.first { $0.folder == site.parkedIn }?.php

                if let line = site.php, line != parkedPHP {
                    Self.appendLine("$ nexus site edit \(host) --php \(line)", to: log)

                    do {
                        Self.appendLine(try await editSite(host, change: SiteChange(php: line)), to: log)
                    } catch let stopped as TaskStopped {
                        throw stopped
                    } catch {
                        record.note("\(host) did not get PHP \(line): \(ErrorText.plain(error))")
                    }
                }

                record.done("\(host) from \(site.folder)")
                continue
            }

            guard !existing.contains(host) else {
                record.note("\(host) is a site of Nexus already, so Nexus kept it as it is.")
                continue
            }

            // One site that Nexus cannot add must not stop the move of the other sites.
            do {
                try await herdMoveAddSite(site, log: log, record: record)
            } catch let stopped as TaskStopped {
                throw stopped
            } catch {
                Self.appendLine("Nexus did not add \(host): \(ErrorText.plain(error))", to: log)
                record.update { $0.skipped.insert(host) }
                record.note("Nexus did not add \(host): \(ErrorText.plain(error))")
            }
        }
    }

    func herdMoveAddSite(_ site: HerdMovePlan.SiteItem, log: URL, record: HerdMoveRecord) async throws {
        let host = site.hosts[0]

        if site.kind == .proxy, let address = site.address {
            let folder = paths.proxies.appending(path: host, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.appendLine("$ nexus site add \(folder.path(percentEncoded: false)) --host \(host) --runs-as proxy --address \(address)", to: log)
            Self.appendLine(try await addSite(folder: folder.path(percentEncoded: false), host: host, aliases: [], php: nil, server: nil, settings: SiteChange(runsAs: .proxy, address: address)), to: log)
            record.done("\(host) as a proxy to \(address)")
            return
        }

        let aliases = Array(site.hosts.dropFirst())
        Self.appendLine("$ nexus site add \(site.folder) --host \(host)\(aliases.isEmpty ? "" : " --alias \(aliases.joined(separator: ","))")\(site.php.map { " --php \($0)" } ?? "")", to: log)
        Self.appendLine(try await addSite(folder: site.folder, host: host, aliases: aliases, php: site.php, server: nil), to: log)
        record.done("\(host) from \(site.folder)")
    }

    func herdMoveIniLines(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async throws {
        for item in plan.ini {
            let current = (try? await customSettings(line: item.line)) ?? []
            let keys = Set(item.lines.map(Self.iniKey))
            let merged = current.filter { !keys.contains(Self.iniKey($0)) } + item.lines
            Self.appendLine("$ nexus ini \(item.line): \(item.lines.joined(separator: ", "))", to: log)

            do {
                Self.appendLine(try await setCustomSettings(line: item.line, lines: merged), to: log)
                record.done("php.ini of PHP \(item.line): \(item.lines.joined(separator: ", "))")
            } catch {
                record.note("Nexus did not take the php.ini lines of PHP \(item.herdPHP): \(ErrorText.plain(error))")
            }
        }
    }

    func herdMoveSiteLines(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async throws {
        let skipped = record.current.skipped

        for site in plan.sites where !site.ownLines.isEmpty && site.kind == .php && !skipped.contains(site.hosts[0]) {
            let host = site.hosts[0]
            let current = (try? await siteLines(host: host)) ?? []
            Self.appendLine("$ nexus site lines \(host): \(site.ownLines.joined(separator: " "))", to: log)

            do {
                Self.appendLine(try await setSiteLines(host: host, lines: current + site.ownLines.filter { !current.contains($0) }), to: log)
                record.done("nginx lines of \(host): \(site.ownLines.joined(separator: " "))")
            } catch {
                record.note("Nexus did not take the nginx lines of \(host): \(ErrorText.plain(error))")
            }
        }
    }

    static func iniKey(_ line: String) -> String {
        let key = line.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? line
        return key == "extension" || key == "zend_extension" ? line : key
    }

    // A database that Nexus has already stays as it is, unless the user chose Replace (decision 2
    // of group 12). Replace first saves a restore point of the copy in Nexus.
    func herdMoveDatabases(_ plan: HerdMovePlan, replacing replaced: Set<String> = [], log: URL, record: HerdMoveRecord) async throws {
        for database in plan.databases {
            guard let line = database.line, let id = ServiceID.of(package: database.kind, line: line) else {
                record.note("Nexus has no server for the database \(database.name), so it did not copy it.")
                continue
            }

            guard let tools = await databaseRuntime(id) else {
                throw RuntimeError.unsupported("\(Self.packageTitle(database.kind, line)) is not installed, so Nexus cannot copy \(database.name).")
            }

            let port = try await port(of: tools)

            // The other app often uses the standard port too. The instance of Nexus moves to a free
            // port for the copy, and back after the other app quits.
            if port == database.port, record.current.movedPorts[id] == nil {
                _ = try await herdMoveAside(id, standard: port, source: plan.source, log: log, record: record)
            }

            let source = DatabaseServer(host: "127.0.0.1", port: database.port, account: database.account, socket: database.socket)
            let replaces = replaced.contains(database.id)
            Self.appendLine("$ nexus db copy \(database.name) --to \(id) --from-port \(database.port.map(String.init) ?? "-")\(replaces ? " --replace" : "")", to: log)

            do {
                let copied = try await copyDatabase(DatabaseCopy(source: source, database: database.name, instance: id, name: database.name, replace: replaces))
                Self.appendLine(copied.text, to: log)
                record.update { $0.copied[database.id] = id }

                if let notice = copied.notice {
                    record.note("The database \(database.name): \(notice)")
                }

                record.done("The database \(database.name) on \(Self.packageTitle(database.kind, line))\(replaces ? ", in place of the old copy" : "")")
            } catch is DatabaseTargetExists {
                record.update { $0.copied[database.id] = id }
                record.note("\(Self.packageTitle(database.kind, line)) has a database \(database.name) already, so Nexus kept it and copied nothing into it. To copy it again, choose Replace in the next move or run: nexus db copy \(database.name) --to \(id) --replace")
                continue
            } catch let stopped as TaskStopped {
                throw stopped
            } catch {
                // The copy reads the source first. A source that does not answer, for example after
                // a stopped move, must not stop a move that keeps the database of Nexus.
                if !replaces, await runningDatabaseExists(database.name, on: id) == true {
                    record.update { $0.copied[database.id] = id }
                    record.note("\(Self.packageTitle(database.kind, line)) has a database \(database.name) already, so Nexus kept it and copied nothing into it. The copy gave: \(ErrorText.plain(error))")
                    continue
                }

                throw RuntimeError.unsupported("Nexus could not copy the database \(database.name). \(ErrorText.plain(error))")
            }

            if tools.kind == .postgresql {
                await herdMoveRoles(from: source, to: tools, log: log, record: record)
            }
        }
    }

    // pg_dump --no-owner copies no roles. But the .env of a site keeps the role of the other app
    // when the port stays the same, and a committed phpunit.xml can name a role such as postgres.
    // Each login role of the source gets a role in Nexus. It is a member of the account of Nexus,
    // because the copy gave the tables to that account.
    func herdMoveRoles(from source: DatabaseServer, to tools: DatabaseTools, log: URL, record: HerdMoveRecord) async {
        do {
            let sourceEndpoint = DatabaseEndpoint(host: source.host, port: source.port ?? tools.kind.standardPort, account: source.account, socket: source.socket)
            let account = try await account(of: tools)
            let targetEndpoint = DatabaseEndpoint(host: "127.0.0.1", port: try await connectionPort(of: tools), account: account)
            let (sourceClient, sourceWork) = try preparedClient(tools, endpoint: sourceEndpoint)
            defer { try? FileManager.default.removeItem(at: sourceWork) }
            let (targetClient, targetWork) = try preparedClient(tools, endpoint: targetEndpoint)
            defer { try? FileManager.default.removeItem(at: targetWork) }

            let loginRoles = "SELECT rolname FROM pg_roles WHERE rolcanlogin AND rolname NOT LIKE 'pg\\_%'"
            let wanted = try await sourceClient.rows(loginRoles).compactMap(\.first)
            let existing = Set(try await targetClient.rows("SELECT rolname FROM pg_roles").compactMap(\.first))
            let owner = DatabaseConfig.identifier(account.user, kind: .postgresql)

            for role in wanted where !existing.contains(role) {
                Self.appendLine("$ CREATE ROLE \(role) LOGIN IN ROLE \(account.user) on \(tools.id)", to: log)
                try await targetClient.query("CREATE ROLE \(DatabaseConfig.identifier(role, kind: .postgresql)) LOGIN IN ROLE \(owner)")
                record.done("The role \(role) on \(tools.id)")
            }
        } catch {
            record.note("Nexus did not copy the roles of PostgreSQL to \(tools.id): \(ErrorText.plain(error))")
        }
    }

    func herdMoveRedis(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async throws {
        for item in plan.redis {
            guard let id = ServiceID.of(package: "redis", line: item.line), let runtime = await installer.installed(name: "redis", line: item.line) else {
                throw RuntimeError.unsupported("Redis \(item.line) is not installed, so Nexus cannot copy the Redis keys.")
            }

            var port = try await ports(for: runtime)[id] ?? 6379

            if port == item.port, record.current.movedPorts[id] == nil {
                port = try await herdMoveAside(id, standard: port, source: plan.source, log: log, record: record)
            }

            Self.appendLine(try await start(id), to: log)

            for _ in 0..<50 where !PortInspector.acceptsLoopbackConnections(port) {
                try await Task.sleep(for: .milliseconds(200))
            }

            let target = port
            let result = await onOwnThread { () -> Result<(copied: Int, problems: [String]), RedisWire.Failure> in
                do {
                    let source = try RedisWire(port: item.port, password: item.password)
                    let destination = try RedisWire(port: target)
                    return .success(try RedisWire.copyKeys(from: source, to: destination))
                } catch {
                    return .failure(RedisWire.Failure(description: String(describing: error)))
                }
            }

            switch result {
            case .success(let copy):
                Self.appendLine("Copied \(copy.copied) keys from port \(item.port) to port \(target).", to: log)
                record.done("\(Count.text(copy.copied, "Redis key")) from \(item.valkey ? "Valkey" : "Redis") on port \(item.port)")

                if !copy.problems.isEmpty {
                    record.note("Some Redis keys did not copy: \(copy.problems.joined(separator: "; "))")
                }
            case .failure(let failure):
                record.note("Nexus could not copy the Redis keys from port \(item.port): \(failure.description)")
            }
        }
    }

    // The waits run at the same time, so three servers that stay take 30 seconds and not 90.
    static func portsThatBecomeFree(_ ports: [Int], within limit: Duration) async -> Set<Int> {
        await withTaskGroup(of: (Int, Bool).self) { group in
            for port in Set(ports) {
                group.addTask { (port, await PortInspector.becomesFree(port, within: limit)) }
            }

            var freed: Set<Int> = []

            for await (port, isFree) in group where isFree {
                freed.insert(port)
            }

            return freed
        }
    }

    // Herd stops its nginx some seconds after its app quits.
    func herdMoveWaitForWebPorts(_ source: MoveSource, log: URL) async {
        guard await supervisor.state(of: ServiceCatalog.nginxID)?.isActive != true else {
            return
        }

        let state = await stateStore.current()
        let ports = [state.ports[ServiceCatalog.httpPortKey] ?? 80, state.ports[ServiceCatalog.httpsPortKey] ?? 443]

        for port in ports {
            let isFree = await PortInspector.becomesFree(port, within: .seconds(30))

            if !isFree {
                Self.appendLine("Port \(port) is still in use 30 seconds after \(source.name) stopped.", to: log)
            }
        }
    }

    func herdMoveTakeOver(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async throws {
        let moved = record.current.movedPorts.sorted(by: { $0.key < $1.key })
        let freed = await Self.portsThatBecomeFree(moved.map(\.value), within: .seconds(30))

        for (id, standard) in moved {
            // The servers of Herd Pro stop with Herd, and MySQL with much data takes many seconds.
            // An instance that keeps its free port keeps it for good, because the .env files get it.
            // A later move must not move it back.
            guard freed.contains(standard) else {
                record.update { $0.movedPorts[id] = nil }
                try? await stateStore.update { $0.movedPorts[id] = nil }
                record.note("\(id) keeps its free port, because another program still uses port \(standard) 30 seconds after \(plan.source.name) stopped. The .env files get that port.")
                continue
            }

            // An instance from an earlier move can be gone by now.
            do {
                try await herdMovePort(id, standard, keeping: nil, source: plan.source, log: log, record: record)
            } catch let stopped as TaskStopped {
                throw stopped
            } catch {
                record.update { $0.movedPorts[id] = nil }
                try? await stateStore.update { $0.movedPorts[id] = nil }
                record.note("\(id) did not get port \(standard) again: \(ErrorText.plain(error)) Run: nexus port \(id) \(standard)")
            }
        }

        await herdMoveWaitForWebPorts(plan.source, log: log)
        Self.appendLine("$ nexus restart nginx", to: log)

        do {
            Self.appendLine(try await restart(ServiceCatalog.nginxID, cause: "The move from \(plan.source.name)"), to: log)
        } catch {
            Self.appendLine("nginx did not restart: \(ErrorText.plain(error))", to: log)
        }

        if let port = resolverPort(for: plan.tld) {
            do {
                try await helper.send(.takeOverResolver(tld: plan.tld, port: port))
                record.done("The domain .\(plan.tld) uses the DNS server of Nexus.")
            } catch {
                record.note("Nexus could not take over the domain .\(plan.tld): \(ErrorText.plain(error))")
            }
        }

        await writeSystemFiles()
    }

    func herdMoveEnvFiles(_ plan: HerdMovePlan, report: URL, log: URL, record: HerdMoveRecord) async throws {
        let skipped = record.current.skipped

        for item in plan.envFiles where !skipped.contains(item.host) {
            Self.keepCopy(of: item.file, in: report, record: record)

            // One site whose configuration does not load must not stop the .env of the other sites.
            do {
                try await herdMoveUseNexus(item.host, databases: plan.databases.filter { $0.sites.contains(item.host) }, finishing: plan.isFinish, log: log, record: record)
            } catch let stopped as TaskStopped {
                throw stopped
            } catch {
                Self.appendLine("The .env of \(item.host) did not change: \(ErrorText.plain(error))", to: log)
                record.note("The .env of \(item.host) did not change: \(ErrorText.plain(error)) After you fix this, click Use Nexus… on the screen of \(item.host).")
            }

            if EnvFile.values(of: URL(filePath: item.file))["MAIL_PORT"] == "2525" {
                Self.appendLine("$ Send the mail of \(item.host) to Nexus", to: log)
                Self.appendLine((try? await sendMailToNexus(host: item.host)) ?? "The mail settings of \(item.host) did not change.", to: log)
            }

            try? await stateStore.update { state in
                _ = state.openMoveItems.envHosts.remove(item.host)
            }
        }
    }

    // Each connection gets the instance that received its database (decision 3 of group 12). A
    // database that Nexus has already counts as received. A plan that finishes a stopped move copies
    // no database, so the main connection then gets the first choice of Use Nexus. In a move, a
    // connection whose database the user turned off keeps its keys. Use Nexus would make an empty
    // database for it.
    func herdMoveUseNexus(_ host: String, databases: [HerdMovePlan.DatabaseItem], finishing: Bool, log: URL, record: HerdMoveRecord) async throws {
        guard let setup = try await useNexusSetup(host: host) else {
            Self.appendLine("The .env of \(host) uses Nexus already.", to: log)
            return
        }

        let copied = record.current.copied
        let instance = { (name: String?) in databases.first { $0.name == name }.flatMap { copied[$0.id] } }
        let main = instance(setup.plan.database?.name) ?? (finishing ? setup.plan.database?.choices.first?.server.id : nil)
        let others = setup.plan.otherDatabases.reduce(into: [String: String]()) { chosen, other in
            chosen[other.connection] = instance(other.name)
        }
        let changes = setup.plan.changes(choosing: main, others: others)

        guard !changes.isEmpty else {
            Self.appendLine("The .env of \(host) uses Nexus already.", to: log)
            return
        }

        Self.appendLine("$ Use Nexus for \(host): \(changes.map(\.key).joined(separator: ", "))", to: log)
        Self.appendLine(try await useNexus(UseNexusRequest(host: host, instance: main, others: others.isEmpty ? nil : others, copy: false, changes: changes)), to: log)
        record.done(".env of \(host): \(changes.map(\.key).joined(separator: ", "))")
    }

    func herdMoveFiles(_ plan: HerdMovePlan, home: URL, report: URL, log: URL, record: HerdMoveRecord) async throws {
        for item in plan.files {
            let file = URL(filePath: item.path).resolvingSymlinksInPath()

            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                continue
            }

            Self.keepCopy(of: item.path, in: report, record: record)
            let changed = item.kind == .shell ? Self.removingLines(item.lines, from: text) : Self.usingNexusPHP(in: text, bin: paths.bin)

            guard changed != text else {
                continue
            }

            try Data(changed.utf8).write(to: file)
            Self.appendLine("Changed \(item.path)", to: log)
            record.done(item.kind == .shell ? "\(Self.shortPath(item.path, home: home)): the lines of \(plan.source.name) are gone" : "\(Self.shortPath(item.path, home: home)): the PHP of Nexus")
        }

        try? await stateStore.update { $0.openMoveItems.files.subtract(plan.files.map(\.path)) }

        let pathLine = ShellPathLine.standard

        if pathLine.state() == .notLast {
            try? pathLine.turnOn()
        }
    }

    // Removes each line once, and more than one empty line in a row that the removal leaves.
    static func removingLines(_ lines: [String], from text: String) -> String {
        var remaining = lines
        var kept: [String] = []

        for line in text.components(separatedBy: "\n") {
            if let index = remaining.firstIndex(of: line) {
                remaining.remove(at: index)
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).isEmpty, kept.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                continue
            }

            kept.append(line)
        }

        return kept.joined(separator: "\n")
    }

    // ".../Herd/bin/php84" becomes ".../Nexus/bin/php", which follows the PHP of the project.
    static func usingNexusPHP(in text: String, bin: URL) -> String {
        let nexusBin = bin.path(percentEncoded: false).hasSuffix("/") ? String(bin.path(percentEncoded: false).dropLast()) : bin.path(percentEncoded: false)

        return text.replacing(#/[^"'\s]*/Library/Application Support/Herd/bin/([a-z]+?)(\d*)\b/#) { match in
            "\(nexusBin)/\(match.1)"
        }
    }

    static func keepCopy(of path: String, in report: URL, record: HerdMoveRecord) {
        let name = path.replacingOccurrences(of: "/", with: "_")
        let copy = report.appending(path: "copies/\(name)")

        guard !FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)) else {
            return
        }

        if (try? FileManager.default.copyItem(at: URL(filePath: path).resolvingSymlinksInPath(), to: copy)) != nil {
            record.update { $0.copies.append((path, copy.path(percentEncoded: false))) }
        }
    }

    func herdMoveChecks(_ plan: HerdMovePlan, log: URL, record: HerdMoveRecord) async {
        let port = await stateStore.current().ports[ServiceCatalog.httpsPortKey] ?? 443
        let skipped = record.current.skipped

        for site in plan.sites where !skipped.contains(site.hosts[0]) {
            let host = site.hosts[0]
            let result = await onOwnThread { Self.check(host: host, port: port) }
            Self.appendLine("https://\(host): \(result)", to: log)
            record.update { $0.checks.append((host, result)) }
        }
    }

    // curl goes to 127.0.0.1 without a name lookup. The URL session of nexusd waited 15 seconds for
    // each .local name in the VM of group 11, while curl and PHP found the same names at once.
    static func check(host: String, port: Int) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/curl")
        process.arguments = ["-sk", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "15", "--resolve", "\(host):\(port):127.0.0.1", "https://\(host):\(port)/"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return "was not checked: \(ErrorText.plain(error))"
        }

        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        guard let status = Int(output), status > 0 else {
            return "does not open (curl ended with \(process.terminationStatus))"
        }

        return status < 500 ? "opens (status \(status))" : "gives an error (status \(status))"
    }

    // MARK: The report

    static func writeHerdReport(plan: HerdMovePlan, record: HerdMoveRecord, failure: String?, home: URL, to folder: URL) {
        let values = record.current
        let name = plan.source.name
        var text = "# The move from \(name)\n\n"

        if let failure {
            text += "The move stopped: \(failure)\n\n"
        }

        text += "## What moved\n\n" + values.lines.map { "- \($0)\n" }.joined()

        if !values.notes.isEmpty || !plan.notes.isEmpty {
            text += "\n## Notes\n\n" + (plan.notes + values.notes).map { "- \($0)\n" }.joined()
        }

        if !values.checks.isEmpty {
            text += "\n## The check of each site\n\n" + values.checks.map { "- https://\($0.host) \($0.result)\n" }.joined()
        }

        if !values.copies.isEmpty {
            text += "\n## Copies of the files that Nexus changed\n\n" + values.copies.map { "- \(shortPath($0.original, home: home)): \($0.copy)\n" }.joined()
        }

        if plan.source == .local {
            text += """

            ## How to go back to Local

            1. Quit Nexus, or stop all its services in the menu bar.
            2. Put back the wp-config.php of each site from its copy above. Local writes each .envrc again when it starts the site.
            3. Open Local and start your sites. Local writes its lines in /etc/hosts again.

            Nexus changed nothing in Local. The database of each site in Local still has its data.

            """
        } else {
            text += """

            ## How to go back to \(name)

            1. Quit Nexus, or stop all its services in the menu bar.
            2. Put back each file from its copy above, for example the .env of each site\(plan.files.isEmpty ? "" : " and ~/.zshrc").
            3. \(plan.source == .herd ? "Open Herd." : "Run valet install in Terminal.") \(name) writes its files for the domain .\(plan.tld) again.

            Nexus changed nothing in \(name). The databases that Nexus copied still have their data.

            """
        }

        try? Data(text.utf8).write(to: folder.appending(path: "report.md"))

        // The Done sheet and the sheet of a stopped move list the notes of the run.
        if let notes = try? JSONEncoder().encode(values.notes) {
            try? notes.write(to: folder.appending(path: notesFile))
        }
    }

    static let notesFile = "notes.json"
}
