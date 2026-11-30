import Foundation
import NexusCore
import NexusIPC
import NexusLaravel

// What nexusd knows about this Mac when it plans the move from Herd. The planner itself reads no
// file and starts no program, so the tests give it these facts.
struct HerdMoveFacts: Sendable {
    var source: MoveSource = .herd
    // A server that listens on a port of this Mac. kind is mysql, mariadb, postgresql, mongodb,
    // redis or valkey.
    struct Server: Sendable, Equatable {
        let kind: String
        let version: String?
    }

    // The files of one project that the plan needs. connections comes from the configuration of a
    // Laravel application. It is nil when the configuration did not load, and the plan then reads
    // the DB_ keys of the .env.
    struct Project: Sendable, Equatable {
        let type: PHPProjectType
        let env: [String: String]?
        let wordPress: [String: String]?
        let projectFiles: [String: [String]]
        var connections: [LocalDatabaseConnection]?
    }

    var home: URL
    var herdRuns: Bool
    // The lines of the manifest, by package name, for example "php": ["8.2", "8.3", "8.4", "8.5"].
    var offered: [String: [String]]
    // Installed packages as "<name>-<line>", for example "php-8.5" and "mysql-8.4".
    var installed: Set<String>
    var packageBytes: [String: Int64]
    var servers: [Int: Server]
    var redisKeys: [Int: Int]
    var projects: [String: Project]
    // The text of each shell file of the user that exists, by path.
    var shellFiles: [String: String]
    // The hosts and the parked folders that Nexus has already, for example after a move.
    var nexusHosts: Set<String> = []
    var nexusParked: Set<String> = []
    // The ports of the database and Redis servers of Nexus.
    var nexusPorts: Set<Int> = []
    // The databases on each SQL server of the plan, by its port.
    var serverDatabases: [Int: [String]] = [:]
    // The items that a move that stopped did not change yet.
    var openMoveItems = OpenMoveItems()
}

enum HerdMovePlanner {
    static let databaseKinds = ["mysql": "mysql", "mariadb": "mariadb", "pgsql": "postgresql", "mongodb": "mongodb"]
    static let redisDrivers: Set<String> = ["CACHE_STORE", "CACHE_DRIVER", "QUEUE_CONNECTION", "SESSION_DRIVER", "BROADCAST_CONNECTION"]
    static let projectFileNames = [".mcp.json", ".cursor/mcp.json", ".vscode/mcp.json", ".junie/mcp/mcp.json", ".ai/mcp/mcp.json", ".gemini/settings.json", "opencode.json"]

    static func plan(setup: HerdSetup, facts: HerdMoveFacts) -> HerdMovePlan {
        var notes: [String] = []
        let phpLines = facts.offered["php"] ?? []
        let defaultPHP = setup.defaultPHP
        let worktrees = Set(setup.workspaces.filter { $0.kind == "worktree" }.map { folderPath($0.folder.standardizedFileURL) })

        func php(for host: String) -> (herd: String?, line: String?) {
            let herd = setup.siteFile(of: host)?.php ?? defaultPHP
            return (herd, herd.flatMap { phpLine(for: $0, offered: phpLines) } ?? phpLines.last)
        }

        var sites: [HerdMovePlan.SiteItem] = []
        var parked: [HerdMovePlan.ParkedFolder] = []

        for folder in setup.parkedFolders {
            let parkedPHP = defaultPHP.flatMap { phpLine(for: $0, offered: phpLines) } ?? phpLines.last ?? "8.4"
            parked.append(HerdMovePlan.ParkedFolder(folder: folderPath(folder), php: parkedPHP))

            for child in subfolders(of: folder) where !worktrees.contains(folderPath(child)) {
                let host = "\(HostName.label(from: child.lastPathComponent)).\(setup.tld)"
                sites.append(siteItem(hosts: [host], folder: child, parkedIn: folder, setup: setup, facts: facts, php: php(for: host)))
            }
        }

        for link in setup.links where !worktrees.contains(folderPath(link.folder)) {
            let hosts = link.names.map { "\($0).\(setup.tld)" }

            guard link.folderExists else {
                notes.append("\(EnglishList.joined(hosts)) of \(facts.source.name) \(hosts.count == 1 ? "points" : "point") to \(folderPath(link.folder)), and that folder is gone. So the move leaves \(hosts.count == 1 ? "it" : "them") out.")
                continue
            }

            sites.removeAll { $0.hosts.first.map(hosts.contains) == true }
            sites.append(siteItem(hosts: hosts, folder: link.folder, parkedIn: nil, setup: setup, facts: facts, php: php(for: hosts[0])))
        }

        for file in setup.siteFiles {
            guard let address = file.proxy, !sites.contains(where: { $0.hosts.contains(file.host) }) else {
                continue
            }

            sites.append(HerdMovePlan.SiteItem(hosts: [file.host], folder: "", kind: .proxy, herdPHP: nil, php: nil, phpChoices: [], address: address))
        }

        let movedSites = sites.filter { site in site.hosts.contains(where: facts.nexusHosts.contains) }
        let inNexus = movedSites.map { $0.hosts[0] }
        sites.removeAll { site in inNexus.contains(site.hosts[0]) }
        parked.removeAll { facts.nexusParked.contains($0.folder) }

        if !inNexus.isEmpty {
            notes.append("\(EnglishList.joined(inNexus)) \(inNexus.count == 1 ? "is" : "are") in Nexus already, so the move leaves \(inNexus.count == 1 ? "it" : "them") out.")
        }

        for site in sites {
            guard let herd = site.herdPHP, let line = site.php, herd != line else {
                continue
            }

            notes.append(VersionLine.isOlder(herd, than: line)
                ? "\(site.hosts[0]) uses PHP \(herd). Nexus has PHP \(phpLines.first ?? line) and newer, so the site gets PHP \(line)."
                : "\(site.hosts[0]) uses PHP \(herd). Nexus has no PHP \(herd) yet, so the site gets PHP \(line) until then.")
        }

        let found = databaseItems(sites: sites, facts: facts)
        let stopped = found.filter { $0.socket == nil && $0.port.map { facts.servers[$0] == nil } == true }
        let databases = found.filter { item in !stopped.contains { $0.id == item.id } }
        notes += stopped.map { database in
            facts.herdRuns
                ? "The server of the database \(database.name) on port \(database.port ?? 0) does not run, so Nexus cannot copy it. Start that server, then open this sheet again."
                : "\(facts.source.name) does not run, so Nexus cannot copy the database \(database.name) from port \(database.port ?? 0). Start \(facts.source.name), then open this sheet again."
        }
        let redis = redisItems(sites: sites, facts: facts)
        // The php.ini lines move with the sites. A plan that only finishes a stopped move has them
        // in Nexus already.
        let ini = sites.isEmpty && parked.isEmpty ? [] : iniItems(setup: setup, phpLines: phpLines)
        // A site in Nexus keeps its .env item while a move that stopped did not change that .env and
        // it still points to a server that is not Nexus. So a retry finishes it (decision 4 of group
        // 12). This changes the rule of commit ebab2bb, which left each site in Nexus out. A site
        // that the user added by hand and keeps on another server is no open item.
        let unfinished = movedSites.filter { site in
            facts.openMoveItems.envHosts.contains(site.hosts[0]) && facts.projects[site.folder].map { pointsOutsideNexus($0, nexusPorts: facts.nexusPorts) } == true
        }
        let envFiles = (sites + unfinished).compactMap { site -> HerdMovePlan.EnvItem? in
            guard site.projectType == .laravel, facts.projects[site.folder]?.env != nil else {
                return nil
            }

            return HerdMovePlan.EnvItem(host: site.hosts[0], file: URL(filePath: site.folder).appending(path: ".env").path(percentEncoded: false))
        }

        if setup.tld != "test" {
            notes.append("\(facts.source.name) uses the domain .\(setup.tld). Nexus uses .test, so each site gets a .test address.")
        }

        // Without sites and databases to move, only a file that a move that stopped did not change
        // yet counts. A file that the user turned off in a move stays as it is.
        let files = shellItems(facts: facts) + projectItems(sites: sites, facts: facts)
        let finishes = sites.isEmpty && parked.isEmpty && databases.isEmpty

        return HerdMovePlan(
            source: facts.source,
            herdRuns: facts.herdRuns,
            tld: setup.tld,
            packages: packages(sites: sites, databases: databases, redis: redis, facts: facts),
            parked: parked,
            sites: sites,
            databases: databases,
            redis: redis,
            ini: ini,
            envFiles: envFiles,
            files: finishes ? files.filter { facts.openMoveItems.files.contains($0.path) } : files,
            notes: notes,
            inNexus: inNexus
        )
    }

    // The same line when Nexus has it. An older version gets the oldest line of Nexus, and a newer
    // version gets the newest line until Nexus has it (owner, 2026-11-24).
    static func phpLine(for version: String, offered: [String]) -> String? {
        let line = majorMinor(version)

        if offered.contains(line) {
            return line
        }

        if let first = offered.first, VersionLine.isOlder(line, than: first) {
            return first
        }

        return offered.last
    }

    // A database goes to the same line or the nearest newer line. A dump of a newer server does
    // not always load into an older one. So only newer lines are choices.
    static func databaseLine(for version: String?, offered: [String]) -> (line: String?, choices: [String]) {
        guard let version else {
            return (offered.last, offered)
        }

        let line = majorMinor(version)
        let newer = offered.filter { $0 == line || $0 == major(version) || VersionLine.isOlder(line, than: $0) }
        let exact = offered.first { $0 == line || $0 == major(version) }

        return (exact ?? newer.first ?? offered.last, newer.isEmpty ? offered : newer)
    }

    // The path of a folder without the / at the end, the key of the facts of its project.
    static func folderPath(_ folder: URL) -> String {
        let path = folder.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    static func majorMinor(_ version: String) -> String {
        version.split(separator: ".").prefix(2).joined(separator: ".")
    }

    static func major(_ version: String) -> String {
        String(version.split(separator: ".").first ?? "")
    }

    static func subfolders(of folder: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []

        return children
            .filter { (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.standardizedFileURL)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // A site file of Valet has a server block for ports 80, 443 and 60, and an alias has a file of
    // its own. The same own line in each of them goes to Nexus once. nginx sends a header once for
    // each line, and a browser refuses a CORS header with more than one value.
    static func siteItem(hosts: [String], folder: URL, parkedIn: URL?, setup: HerdSetup, facts: HerdMoveFacts, php: (herd: String?, line: String?)) -> HerdMovePlan.SiteItem {
        let path = folderPath(folder)
        let ownLines = hosts.flatMap { setup.siteFile(of: $0)?.ownLines ?? [] }.reduce(into: [String]()) { lines, line in
            if !lines.contains(line) {
                lines.append(line)
            }
        }

        return HerdMovePlan.SiteItem(
            hosts: hosts,
            folder: path,
            kind: .php,
            herdPHP: php.herd,
            php: php.line,
            phpChoices: facts.offered["php"] ?? [],
            parkedIn: parkedIn.map(folderPath),
            projectType: facts.projects[path]?.type ?? .other,
            ownLines: ownLines
        )
    }

    struct Endpoint: Hashable {
        let kind: String
        let port: Int?
        let socket: String?
        let name: String
        let account: DatabaseAccount
    }

    static func databaseItems(sites: [HerdMovePlan.SiteItem], facts: HerdMoveFacts) -> [HerdMovePlan.DatabaseItem] {
        var endpoints: [Endpoint] = []
        var sitesOf: [Endpoint: [String]] = [:]

        for site in sites {
            for endpoint in databaseEndpoints(of: facts.projects[site.folder], servers: facts.servers, serverDatabases: facts.serverDatabases) {
                if sitesOf[endpoint] == nil {
                    endpoints.append(endpoint)
                }

                if sitesOf[endpoint]?.contains(site.hosts[0]) != true {
                    sitesOf[endpoint, default: []].append(site.hosts[0])
                }
            }
        }

        let items = endpoints.map { endpoint in
            let version = endpoint.port.flatMap { facts.servers[$0]?.version }
            let target = databaseLine(for: version, offered: facts.offered[endpoint.kind] ?? [])

            return HerdMovePlan.DatabaseItem(name: endpoint.name, kind: endpoint.kind, version: version, port: endpoint.port, socket: endpoint.socket, account: endpoint.account, line: target.line, lineChoices: target.choices, sites: sitesOf[endpoint] ?? [])
        }

        return items + unusedDatabases(next: items, facts: facts)
    }

    // Tests often use a copy of a database with a suffix, for example shop_testing or shop_test_1
    // of parallel tests. No connection names them. So the plan offers them, and they are off.
    static func unusedDatabases(next items: [HerdMovePlan.DatabaseItem], facts: HerdMoveFacts) -> [HerdMovePlan.DatabaseItem] {
        var offered: [HerdMovePlan.DatabaseItem] = []

        for item in items where item.kind != "mongodb" && item.socket == nil {
            guard let port = item.port else {
                continue
            }

            let names = (facts.serverDatabases[port] ?? []).filter { name in
                name.hasPrefix("\(item.name)_") && !(items + offered).contains { $0.port == port && $0.name == name }
            }

            offered += names.sorted().map { name in
                HerdMovePlan.DatabaseItem(name: name, kind: item.kind, version: item.version, port: port, account: item.account, line: item.line, lineChoices: item.lineChoices, sites: item.sites, unused: true)
            }
        }

        return offered
    }

    // Each connection of the configuration, else the DB_ keys of the .env or wp-config.php. The
    // connections of a new application for the other drivers read the keys of the default
    // connection, for example pgsql with DB_DATABASE on the port of MySQL. So another connection
    // counts only when its server runs, speaks its protocol and has its database, and when no
    // connection before it reaches the same database.
    static func databaseEndpoints(of project: HerdMoveFacts.Project?, servers: [Int: HerdMoveFacts.Server], serverDatabases: [Int: [String]] = [:]) -> [Endpoint] {
        guard let connections = project?.connections else {
            return databaseEndpoint(of: project, servers: servers).map { [$0] } ?? []
        }

        var endpoints: [Endpoint] = []

        for connection in connections {
            guard let driverKind = databaseKinds[connection.driver] else {
                continue
            }

            let port = connection.port ?? standardPort(of: driverKind)
            let server = servers[port]
            let sameProtocol = server.map { mysqlProtocol.contains($0.kind) && mysqlProtocol.contains(driverKind) || $0.kind == driverKind } ?? false
            let kind = sameProtocol ? server?.kind ?? driverKind : driverKind

            if !connection.isDefault {
                let exists = serverDatabases[port]?.contains(connection.database) == true
                let reachedBefore = endpoints.contains { $0.port == port && $0.name == connection.database }

                guard connection.socket == nil, sameProtocol, exists, !reachedBefore else {
                    continue
                }
            }

            endpoints.append(Endpoint(kind: kind, port: port, socket: connection.socket, name: connection.database, account: connection.account))
        }

        return endpoints
    }

    static let mysqlProtocol: Set<String> = ["mysql", "mariadb"]

    // The port and the account of each SQL server that a project names, before the plan checks the
    // connections. nexusd reads the databases of these servers with them.
    static func serverAccounts(of project: HerdMoveFacts.Project) -> [(kind: String, port: Int, account: DatabaseAccount)] {
        guard let connections = project.connections else {
            return databaseEndpoint(of: project, servers: [:]).flatMap { endpoint in
                endpoint.port.map { [(endpoint.kind, $0, endpoint.account)] }
            } ?? []
        }

        return connections.compactMap { connection in
            guard connection.socket == nil, let kind = databaseKinds[connection.driver], kind != "mongodb" else {
                return nil
            }

            return (kind, connection.port ?? standardPort(of: kind), connection.account)
        }
    }

    static func databaseEndpoint(of project: HerdMoveFacts.Project?, servers: [Int: HerdMoveFacts.Server]) -> Endpoint? {
        if let env = project?.env, let connection = env["DB_CONNECTION"], var kind = databaseKinds[connection], let name = env["DB_DATABASE"], !name.isEmpty {
            let host = env["DB_HOST"] ?? "127.0.0.1"

            guard ["127.0.0.1", "localhost", "::1"].contains(host) else {
                return nil
            }

            let port = env["DB_PORT"].flatMap(Int.init) ?? standardPort(of: kind)

            if kind == "mysql", servers[port]?.kind == "mariadb" {
                kind = "mariadb"
            }

            return Endpoint(kind: kind, port: port, socket: env["DB_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }, name: name, account: DatabaseAccount(user: env["DB_USERNAME"] ?? "root", password: env["DB_PASSWORD"] ?? ""))
        }

        if let config = project?.wordPress, let name = config["DB_NAME"], let host = config["DB_HOST"] {
            let address = DatabaseAddress(dbHost: host)
            let port = address.localPort ?? (host.lowercased().hasPrefix("localhost") ? DatabaseAddress.standardPort : nil)

            guard let port else {
                return nil
            }

            let kind = servers[port]?.kind == "mariadb" ? "mariadb" : "mysql"
            return Endpoint(kind: kind, port: port, socket: nil, name: name, account: DatabaseAccount(user: config["DB_USER"] ?? "root", password: config["DB_PASSWORD"] ?? ""))
        }

        return nil
    }

    // The database or the Redis server in the .env is on this Mac, on a port that no server of
    // Nexus has. A server on another computer or a socket is not part of a move.
    static func pointsOutsideNexus(_ env: [String: String], nexusPorts: Set<Int>) -> Bool {
        let localHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
        var ports: [Int] = []

        if let kind = databaseKinds[env["DB_CONNECTION"] ?? ""], localHosts.contains(env["DB_HOST"] ?? "127.0.0.1"), (env["DB_SOCKET"] ?? "").isEmpty {
            ports.append(env["DB_PORT"].flatMap(Int.init) ?? standardPort(of: kind))
        }

        if redisDrivers.contains(where: { env[$0] == "redis" }), localHosts.contains(env["REDIS_HOST"] ?? "127.0.0.1") {
            ports.append(env["REDIS_PORT"].flatMap(Int.init) ?? 6379)
        }

        return ports.contains { !nexusPorts.contains($0) }
    }

    // The default connection of the configuration counts too, because config/database.php can set
    // its port. The other connections do not count: after a move the servers of the other app are
    // gone, so nothing shows which of them are real.
    static func pointsOutsideNexus(_ project: HerdMoveFacts.Project, nexusPorts: Set<Int>) -> Bool {
        guard let env = project.env else {
            return false
        }

        if let connection = project.connections?.first(where: { $0.isDefault && $0.socket == nil }), let kind = databaseKinds[connection.driver] {
            let port = connection.port ?? standardPort(of: kind)

            if !nexusPorts.contains(port) {
                return true
            }
        }

        return pointsOutsideNexus(env, nexusPorts: nexusPorts)
    }

    static func standardPort(of kind: String) -> Int {
        kind == "postgresql" ? 5432 : kind == "mongodb" ? 27017 : 3306
    }

    static func redisItems(sites: [HerdMovePlan.SiteItem], facts: HerdMoveFacts) -> [HerdMovePlan.RedisItem] {
        var ports: [Int] = []
        var passwords: [Int: String] = [:]
        var sitesOf: [Int: [String]] = [:]

        for site in sites {
            guard let env = facts.projects[site.folder]?.env, redisDrivers.contains(where: { env[$0] == "redis" }) else {
                continue
            }

            let host = env["REDIS_HOST"] ?? "127.0.0.1"
            let port = env["REDIS_PORT"].flatMap(Int.init) ?? 6379

            guard ["127.0.0.1", "localhost"].contains(host), let server = facts.servers[port], ["redis", "valkey"].contains(server.kind) else {
                continue
            }

            if !ports.contains(port) {
                ports.append(port)
            }

            if let password = env["REDIS_PASSWORD"], !password.isEmpty, password != "null" {
                passwords[port] = password
            }

            sitesOf[port, default: []].append(site.hosts[0])
        }

        let lines = facts.offered["redis"] ?? []

        return ports.map { port in
            let server = facts.servers[port]
            let valkey = server?.kind == "valkey"
            let line = valkey ? lines.last : databaseLine(for: server?.version, offered: lines).line

            return HerdMovePlan.RedisItem(port: port, password: passwords[port], valkey: valkey, version: server?.version, keys: facts.redisKeys[port], line: line ?? "8", sites: sitesOf[port] ?? [])
        }
    }

    static func iniItems(setup: HerdSetup, phpLines: [String]) -> [HerdMovePlan.IniItem] {
        var items: [HerdMovePlan.IniItem] = []

        for (herd, lines) in setup.phpIniLines.sorted(by: { VersionLine.isOlder($0.key, than: $1.key) }) {
            guard let line = phpLine(for: herd, offered: phpLines) else {
                continue
            }

            if let index = items.firstIndex(where: { $0.line == line }) {
                if herd == line {
                    items[index] = HerdMovePlan.IniItem(herdPHP: herd, line: line, lines: lines)
                }
                continue
            }

            items.append(HerdMovePlan.IniItem(herdPHP: herd, line: line, lines: lines))
        }

        return items
    }

    static func packages(sites: [HerdMovePlan.SiteItem], databases: [HerdMovePlan.DatabaseItem], redis: [HerdMovePlan.RedisItem], facts: HerdMoveFacts) -> [HerdMovePlan.Package] {
        var needed: [(name: String, line: String, reason: String)] = []

        func need(_ name: String, _ line: String?, for reason: String) {
            guard let line, !facts.installed.contains("\(name)-\(line)") else {
                return
            }

            if let index = needed.firstIndex(where: { $0.name == name && $0.line == line }) {
                needed[index].reason += ", \(reason)"
                return
            }

            needed.append((name, line, reason))
        }

        for site in sites where site.kind == .php {
            need("php", site.php, for: site.hosts[0])
        }

        for database in databases {
            need(database.kind, database.line, for: database.name)
        }

        for server in redis {
            need("redis", server.line, for: "the Redis keys")
        }

        return needed.map { HerdMovePlan.Package(name: $0.name, line: $0.line, reason: "for \($0.reason)", bytes: facts.packageBytes["\($0.name)-\($0.line)"]) }
    }

    // The lines that Herd wrote to a shell file: its comments, its exports and the line that loads
    // its shell script.
    static func shellItems(facts: HerdMoveFacts) -> [HerdMovePlan.FileItem] {
        facts.shellFiles.sorted { $0.key < $1.key }.compactMap { path, text in
            let lines = herdShellLines(in: text)
            return lines.isEmpty ? nil : HerdMovePlan.FileItem(path: path, kind: .shell, lines: lines)
        }
    }

    // The line that loads nvm is the same in the own setup of nvm. So it counts only right after
    // the NVM_DIR of Herd.
    static func herdShellLines(in text: String) -> [String] {
        var lines: [String] = []
        var afterHerdNVM = false

        for line in text.components(separatedBy: "\n") {
            if afterHerdNVM, line.hasPrefix("[ -s \"$NVM_DIR/nvm.sh\" ]") {
                lines.append(line)
            } else if isHerdShellLine(line) {
                lines.append(line)
            }

            afterHerdNVM = line.hasPrefix("export NVM_DIR=") && line.contains("/Application Support/Herd/")
        }

        return lines
    }

    static func isHerdShellLine(_ line: String) -> Bool {
        line.hasPrefix("# Herd injected")
            || line.contains("/Application Support/Herd/")
            || line.contains("/Applications/Herd.app/")
    }

    static func projectItems(sites: [HerdMovePlan.SiteItem], facts: HerdMoveFacts) -> [HerdMovePlan.FileItem] {
        sites.flatMap { site in
            (facts.projects[site.folder]?.projectFiles ?? [:]).sorted { $0.key < $1.key }.map { path, lines in
                HerdMovePlan.FileItem(path: path, kind: .project, lines: lines)
            }
        }
    }
}
