import Foundation
import NexusCore

// What "Use Nexus…" changes in the .env of the main checkout of a Laravel site (owner,
// 2026-11-14). Each part holds only the keys that do not use Nexus now. A part that needs a change
// of a key that the configuration fixes is not in the plan, because Nexus cannot make it work.
public struct UseNexusPlan: Sendable, Equatable {
    // A database instance of Nexus. name is the name in the sheet, for example MySQL 8.4. socket is
    // the socket file of MySQL and MariaDB, and run/.s.PGSQL.<port> for PostgreSQL.
    public struct Server: Sendable, Equatable {
        public let id: String
        public let name: String
        public let kind: DatabaseKind
        public let version: String
        public let port: Int
        public let socket: String
        public let account: DatabaseAccount

        public init(id: String, name: String, kind: DatabaseKind, version: String, port: Int, socket: String, account: DatabaseAccount) {
            self.id = id
            self.name = name
            self.kind = kind
            self.version = version
            self.port = port
            self.socket = socket
            self.account = account
        }
    }

    public struct RedisServer: Sendable, Equatable {
        public let id: String
        public let port: Int
        public let running: Bool

        public init(id: String, port: Int, running: Bool) {
            self.id = id
            self.port = port
            self.running = running
        }
    }

    // envText is the .env of the main checkout. hosts holds the host of the site, then its
    // aliases. url is the URL of the site in Nexus.
    public struct Input: Sendable {
        public let envText: String
        public let hosts: [String]
        public let url: String
        public let httpsPort: Int
        public let databaseServers: [Server]
        public let redisServers: [RedisServer]

        public init(envText: String, hosts: [String], url: String, httpsPort: Int, databaseServers: [Server], redisServers: [RedisServer]) {
            self.envText = envText
            self.hosts = hosts
            self.url = url
            self.httpsPort = httpsPort
            self.databaseServers = databaseServers
            self.redisServers = redisServers
        }
    }

    // The old server, as the copy and the check reach it. host is for the client. For a socket of
    // PostgreSQL, host is the folder of the socket. socket is the socket file.
    public struct Source: Sendable, Equatable {
        public let kind: DatabaseKind
        public let host: String
        public let port: Int
        public let socket: String?
        public let account: DatabaseAccount

        public init(kind: DatabaseKind, host: String, port: Int, socket: String?, account: DatabaseAccount) {
            self.kind = kind
            self.host = host
            self.port = port
            self.socket = socket
            self.account = account
        }
    }

    public struct Choice: Sendable, Equatable {
        public let server: Server
        public let changes: [EnvValueChange]

        public init(server: Server, changes: [EnvValueChange]) {
            self.server = server
            self.changes = changes
        }
    }

    // name is nil when the connection names no database, or a name that Nexus cannot use. Nexus
    // then does not copy or make a database.
    public struct Database: Sendable, Equatable {
        public let connection: String
        public let name: String?
        public let source: Source
        public let choices: [Choice]

        public init(connection: String, name: String?, source: Source, choices: [Choice]) {
            self.connection = connection
            self.name = name
            self.source = source
            self.choices = choices
        }

        // The choice of a connection other than the default connection. others maps a connection
        // to an instance. Without an instance there, the first choice counts.
        public func choice(in others: [String: String]) -> Choice? {
            guard let instance = others[connection] else {
                return choices.first
            }

            return choices.first { $0.server.id == instance }
        }
    }

    // appURLValue is the value that Laravel reads now.
    public var appURL: EnvValueChange?
    public var appURLValue: String?
    public var database: Database?
    // Each SQL connection other than the default connection that does not use Nexus, in the order
    // of config/database.php (owner, decision 3 of group 12). Each one gets its own instance.
    public var otherDatabases: [Database] = []
    public var redis: [EnvValueChange] = []
    // The Redis server of Nexus that the Redis changes point to. "Use Nexus" starts it.
    public var redisServer: String?

    public var isEmpty: Bool {
        appURL == nil && database == nil && otherDatabases.isEmpty && redis.isEmpty
    }

    // The same order as UseNexusInfo.changes(choosing:others:). The sheet sends those changes.
    // others maps a connection of otherDatabases to an instance.
    public func changes(choosing instance: String?, others: [String: String] = [:]) -> [EnvValueChange] {
        let choice = database?.choices.first { $0.server.id == instance }
        let otherChanges = otherDatabases.map { $0.choice(in: others)?.changes ?? [] }
        let lists = [appURL.map { [$0] } ?? [], choice?.changes ?? []] + otherChanges + [redis]

        return EnvValueChange.withoutRepeatedKeys(lists).flatMap { $0 }
    }

    private typealias NeededChange = (setting: ConfigSetting?, value: String?)

    public init(configuration: LaravelConfiguration, input: Input) {
        let values = EnvFile.values(in: input.envText)
        let settings = configuration.settings

        addAppURL(settings, input: input, values: values)
        database = Self.database(Self.text(settings["database.default"]?.value), settings: settings, input: input, values: values)

        if database == nil {
            addMongoDB(configuration, input: input, values: values)
        }

        otherDatabases = Self.otherConnections(configuration, values: values).compactMap { name in
            Self.database(name, settings: settings, input: input, values: values)
        }

        addRedis(configuration, input: input, values: values)
    }

    // Without the version of the old server, the rule of a new database applies (owner,
    // 2026-11-06): the same kind first, and for MySQL first mysql-8.4. With a version, the server
    // of the same kind with the closest version comes first, because the data then needs the
    // fewest changes. The other kind of the protocol follows, the newest first.
    public static func ordered(_ choices: [Choice], kind: DatabaseKind, oldVersion: String?) -> [Choice] {
        let newestFirst = choices.sorted { isNewer($0.server, than: $1.server) }

        guard let oldVersion, let old = versionNumber(oldVersion) else {
            let sameKind = newestFirst.filter { $0.server.kind == kind }
            let preferred = kind == .mysql ? sameKind.filter { $0.server.id == "mysql-8.4" } : []

            return preferred + sameKind.filter { !preferred.contains($0) } + newestFirst.filter { $0.server.kind != kind }
        }

        let oldKind = oldKind(kind, version: oldVersion)
        let closestFirst = newestFirst.filter { $0.server.kind == oldKind }.sorted { first, second in
            let firstDistance = abs((versionNumber(first.server.version) ?? 0) - old)
            let secondDistance = abs((versionNumber(second.server.version) ?? 0) - old)

            guard firstDistance != secondDistance else {
                return isNewer(first.server, than: second.server)
            }

            return firstDistance < secondDistance
        }

        return closestFirst + newestFirst.filter { $0.server.kind != oldKind }
    }

    // The driver mysql can reach a MariaDB, and the driver mariadb a MySQL. The version of the
    // server tells them apart.
    public static func oldKind(_ kind: DatabaseKind, version: String?) -> DatabaseKind {
        guard kind.usesMySQLProtocol, let version else {
            return kind
        }

        return version.contains("MariaDB") ? .mariadb : .mysql
    }

    private mutating func addAppURL(_ settings: [String: ConfigSetting], input: Input, values: [String: String]) {
        guard let setting = settings["app.url"] else {
            return
        }

        let value = Self.text(setting.value)

        guard !Self.usesNexus(url: value, input: input), let change = Self.change(setting, to: input.url, values: values) else {
            return
        }

        appURL = change
        appURLValue = value
    }

    private static func usesNexus(url: String, input: Input) -> Bool {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https", let host = components.host?.lowercased() else {
            return false
        }

        let hosts = Set(input.hosts.map { $0.lowercased() })

        return hosts.contains(host) && (components.port ?? 443) == input.httpsPort && ["", "/"].contains(components.path)
    }

    // A SQL connection on this Mac that does not use a server of Nexus. The default connection and
    // each other connection follow this rule.
    private static func database(_ connection: String, settings: [String: ConfigSetting], input: Input, values: [String: String]) -> Database? {
        let path = "database.connections.\(connection)"
        let driver = text(settings["\(path).driver"]?.value)

        guard !connection.isEmpty, let kind = Self.kind(ofDriver: driver), text(settings["\(path).url"]?.value).isEmpty else {
            return nil
        }

        let address = ConnectionAddress(path: path, driver: driver, settings: settings)
        let servers = input.databaseServers.filter { $0.kind.laravelConnections == kind.laravelConnections }

        guard address.isOnThisMac, !servers.isEmpty, !servers.contains(where: { address.reaches(port: $0.port, socket: $0.socket) }) else {
            return nil
        }

        let choices = servers.compactMap { choice(of: $0, path: path, settings: settings, values: values) }

        guard !choices.isEmpty else {
            return nil
        }

        let name = text(WorkspaceEnvPlan.value("database", at: path, settings: settings))

        return Database(
            connection: connection,
            name: try? DatabaseName.validated(name),
            source: source(address, kind: kind, path: path, settings: settings),
            choices: ordered(choices, kind: kind, oldVersion: nil)
        )
    }

    // config/database.php of a new Laravel application has a connection for each driver. These
    // connections read the server keys of the default connection, or keys that the .env does not
    // set. So another connection counts only when the .env sets a server key that no connection
    // before it reads. A connection that reads only the server keys of a connection before it moves
    // together with that connection.
    private static func otherConnections(_ configuration: LaravelConfiguration, values: [String: String]) -> [String] {
        let settings = configuration.settings
        let defaultConnection = text(settings["database.default"]?.value)
        var readKeys = serverKeys(of: defaultConnection, settings: settings)
        var names: [String] = []

        for name in configuration.databaseConnections where name != defaultConnection {
            let keys = serverKeys(of: name, settings: settings)
            let ownKeys = keys.subtracting(readKeys)
            readKeys.formUnion(keys)

            if ownKeys.contains(where: { values[$0] != nil }) {
                names.append(name)
            }
        }

        return names
    }

    // The keys that say which server a connection reaches.
    private static func serverKeys(of connection: String, settings: [String: ConfigSetting]) -> Set<String> {
        let path = "database.connections.\(connection)"

        return Set(["host", "port", "unix_socket"].compactMap { WorkspaceEnvPlan.setting($0, at: path, settings: settings) }.flatMap(\.keys))
    }

    // A server that needs a change of a key that the configuration fixes is no choice.
    private static func choice(of server: Server, path: String, settings: [String: ConfigSetting], values: [String: String]) -> Choice? {
        func setting(_ name: String) -> ConfigSetting? {
            WorkspaceEnvPlan.setting(name, at: path, settings: settings)
        }

        let host = setting("host").map { text($0.value) } ?? WorkspaceEnvPlan.serverHost
        let port = WorkspaceEnvPlan.port(path, settings: settings) ?? server.kind.standardPort
        var needed: [NeededChange] = []

        if host != WorkspaceEnvPlan.serverHost {
            needed.append((setting("host"), WorkspaceEnvPlan.serverHost))
        }

        if port != server.port {
            needed.append((setting("port"), String(server.port)))
        }

        // A socket line goes out. A socket from a default of config/database.php gets an empty
        // line, because the key then has no line to remove.
        if let socket = setting("unix_socket"), !text(socket.value).isEmpty {
            let hasLine = socket.keys.first.map { values[$0] != nil } ?? false
            needed.append((socket, hasLine ? nil : ""))
        }

        if text(setting("username")?.value) != server.account.user {
            needed.append((setting("username"), server.account.user))
        }

        if text(setting("password")?.value) != server.account.password {
            needed.append((setting("password"), server.account.password))
        }

        return changes(needed, values: values).map { Choice(server: server, changes: $0) }
    }

    private static func source(_ address: ConnectionAddress, kind: DatabaseKind, path: String, settings: [String: ConfigSetting]) -> Source {
        let port = WorkspaceEnvPlan.port(path, settings: settings) ?? kind.standardPort
        let account = DatabaseAccount(
            user: text(WorkspaceEnvPlan.value("username", at: path, settings: settings)),
            password: text(WorkspaceEnvPlan.value("password", at: path, settings: settings))
        )

        switch address {
        case .socket(let file):
            let host = kind.usesMySQLProtocol ? "localhost" : (file as NSString).deletingLastPathComponent
            return Source(kind: kind, host: host, port: port, socket: file, account: account)
        case .localhostSocket(let tcpPort):
            return Source(kind: kind, host: WorkspaceEnvPlan.serverHost, port: tcpPort, socket: nil, account: account)
        case .tcp(let host, let tcpPort):
            let clientHost = host.lowercased() == "localhost" ? WorkspaceEnvPlan.serverHost : host
            return Source(kind: kind, host: clientHost, port: tcpPort, socket: nil, account: account)
        }
    }

    // A MongoDB connection is often a second connection next to SQL. So it gets the database part
    // when the default connection needs no change. A second run of "Use Nexus" then changes the
    // other connection. Only a server on this Mac counts, as for SQL, and not a URL of MongoDB Atlas.
    private mutating func addMongoDB(_ configuration: LaravelConfiguration, input: Input, values: [String: String]) {
        let settings = configuration.settings
        let servers = input.databaseServers.filter { $0.kind == .mongodb }
        let defaultConnection = Self.text(settings["database.default"]?.value)
        let names = configuration.databaseConnections.filter { $0 == defaultConnection } + configuration.databaseConnections.filter { $0 != defaultConnection }

        for name in names {
            let path = "database.connections.\(name)"

            guard let server = LaravelMongoDBConnection(path: path, settings: settings), let port = server.port, ConnectionURL.isLocal(server.host), !servers.contains(where: { $0.port == port }) else {
                continue
            }

            let choices = servers.compactMap { Self.mongoDBChoice(of: $0, path: path, settings: settings, values: values) }

            guard !choices.isEmpty else {
                continue
            }

            let host = server.host.lowercased() == "localhost" ? WorkspaceEnvPlan.serverHost : server.host
            let source = Source(kind: .mongodb, host: host, port: port, socket: nil, account: Self.mongoDBAccount(path: path, settings: settings))

            database = Database(connection: name, name: try? DatabaseName.validated(server.database), source: source, choices: Self.ordered(choices, kind: .mongodb, oldVersion: nil))
            return
        }
    }

    // A connection with dsn gets a new URL. A connection with host and port gets new values of
    // these keys. A MongoDB of Nexus without a password has no user.
    private static func mongoDBChoice(of server: Server, path: String, settings: [String: ConfigSetting], values: [String: String]) -> Choice? {
        func setting(_ name: String) -> ConfigSetting? {
            WorkspaceEnvPlan.setting(name, at: path, settings: settings)
        }

        if let dsn = setting("dsn"), !text(dsn.value).isEmpty {
            let database = MongoDBURL(text(dsn.value))?.database ?? ""
            return changes([(dsn, mongoDBURL(port: server.port, account: server.account, database: database))], values: values).map { Choice(server: server, changes: $0) }
        }

        let user = server.account.password.isEmpty ? "" : server.account.user
        let hostSetting = LaravelMongoDBConnection.hostSetting(path: path, settings: settings)
        let host = text(hostSetting?.value)
        var needed: [NeededChange] = []

        if host.contains(":") {
            needed.append((hostSetting, "\(WorkspaceEnvPlan.serverHost):\(server.port)"))
        } else {
            if host != WorkspaceEnvPlan.serverHost {
                needed.append((hostSetting, WorkspaceEnvPlan.serverHost))
            }

            if (WorkspaceEnvPlan.port(path, settings: settings) ?? DatabaseKind.mongodb.standardPort) != server.port {
                needed.append((setting("port"), String(server.port)))
            }
        }

        if text(setting("username")?.value) != user {
            needed.append((setting("username"), user))
        }

        if text(setting("password")?.value) != server.account.password {
            needed.append((setting("password"), server.account.password))
        }

        return changes(needed, values: values).map { Choice(server: server, changes: $0) }
    }

    // The user of a MongoDB of Nexus is in the database admin. The URL spec of MongoDB needs the
    // slash before the options.
    static func mongoDBURL(port: Int, account: DatabaseAccount, database: String) -> String {
        var components = URLComponents()
        components.scheme = "mongodb"
        components.host = WorkspaceEnvPlan.serverHost
        components.port = port

        guard !account.password.isEmpty else {
            components.path = database.isEmpty ? "" : "/\(database)"
            return components.string ?? ""
        }

        components.user = account.user
        components.password = account.password
        components.path = "/\(database)"
        components.queryItems = [URLQueryItem(name: "authSource", value: "admin")]
        return components.string ?? ""
    }

    // The account of the old server, from the URL or from username and password.
    private static func mongoDBAccount(path: String, settings: [String: ConfigSetting]) -> DatabaseAccount {
        let dsn = text(WorkspaceEnvPlan.value("dsn", at: path, settings: settings))

        if let components = URLComponents(string: dsn), let user = components.user {
            return DatabaseAccount(user: user, password: components.password ?? "")
        }

        return DatabaseAccount(
            user: text(WorkspaceEnvPlan.value("username", at: path, settings: settings)),
            password: text(WorkspaceEnvPlan.value("password", at: path, settings: settings))
        )
    }

    // The newest running server, else the newest one. Each key changes one time, also when more
    // connections read it.
    private mutating func addRedis(_ configuration: LaravelConfiguration, input: Input, values: [String: String]) {
        let newestFirst = input.redisServers.sorted { $0.id.compare($1.id, options: .numeric) == .orderedDescending }

        guard WorkspaceEnvPlan.usesRedis(configuration), let server = newestFirst.first(where: \.running) ?? newestFirst.first else {
            return
        }

        let settings = configuration.settings
        let nexusPorts = Set(input.redisServers.map(\.port))
        var changes: [EnvValueChange] = []

        for name in configuration.redisConnections {
            let path = "database.redis.\(name)"
            let host = WorkspaceEnvPlan.value("host", at: path, settings: settings)?.description ?? WorkspaceEnvPlan.serverHost
            let port = WorkspaceEnvPlan.port(path, settings: settings) ?? ConnectionURL.Kind.redis.standardPort
            let isSocket = host.hasPrefix("/")

            guard Self.text(settings["\(path).url"]?.value).isEmpty, isSocket || WorkspaceEnvPlan.localHosts.contains(host.lowercased()) else {
                continue
            }

            if !isSocket, nexusPorts.contains(port) {
                continue
            }

            var needed: [NeededChange] = []

            if host != WorkspaceEnvPlan.serverHost {
                needed.append((WorkspaceEnvPlan.setting("host", at: path, settings: settings), WorkspaceEnvPlan.serverHost))
            }

            if port != server.port {
                needed.append((WorkspaceEnvPlan.setting("port", at: path, settings: settings), String(server.port)))
            }

            let password = WorkspaceEnvPlan.setting("password", at: path, settings: settings)

            if !Self.text(password?.value).isEmpty {
                needed.append((password, ""))
            }

            guard let connectionChanges = Self.changes(needed, values: values) else {
                continue
            }

            for change in connectionChanges where !changes.contains(where: { $0.key == change.key }) {
                changes.append(change)
            }
        }

        redis = changes
        redisServer = changes.isEmpty ? nil : server.id
    }

    // nil when Nexus cannot change one of the settings.
    private static func changes(_ needed: [NeededChange], values: [String: String]) -> [EnvValueChange]? {
        var changes: [EnvValueChange] = []

        for item in needed {
            guard let change = change(item.setting, to: item.value, values: values) else {
                return nil
            }

            changes.append(change)
        }

        return changes
    }

    // nil when Nexus cannot change the setting: the configuration fixes it, or the key is only a
    // part of the value.
    private static func change(_ setting: ConfigSetting?, to newValue: String?, values: [String: String]) -> EnvValueChange? {
        guard let setting, setting.exact, let key = setting.keys.first else {
            return nil
        }

        return EnvValueChange(key: key, oldValue: values[key], newValue: newValue)
    }

    // A null value counts as an empty text.
    private static func text(_ value: ConfigValue?) -> String {
        guard let value, value != .null else {
            return ""
        }

        return value.description
    }

    private static func kind(ofDriver driver: String) -> DatabaseKind? {
        switch driver {
        case "mysql": .mysql
        case "mariadb": .mariadb
        case "pgsql": .postgresql
        default: nil
        }
    }

    private static func isNewer(_ first: Server, than second: Server) -> Bool {
        let order = first.version.compare(second.version, options: .numeric)

        guard order != .orderedSame else {
            return first.id.compare(second.id, options: .numeric) == .orderedDescending
        }

        return order == .orderedDescending
    }

    // major * 1000 + minor, from the start of a version text such as 8.0.35 or 10.11.6-MariaDB.
    private static func versionNumber(_ version: String) -> Int? {
        guard let match = version.firstMatch(of: #/(\d+)(?:\.(\d+))?/#), let major = Int(match.1) else {
            return nil
        }

        return major * 1000 + (match.2.flatMap { Int($0) } ?? 0)
    }
}
