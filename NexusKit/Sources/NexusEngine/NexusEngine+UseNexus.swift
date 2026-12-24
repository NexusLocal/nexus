import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusMongoDB
import NexusRuntime
import NexusSupervisor

// "Use Nexus…" of a Laravel site (owner, 2026-11-14). Nexus changes the keys of the .env of the
// main checkout that point to another server, for example MAMP PRO. With a copy, the data comes
// first. The .env changes only after the copy, so a failed copy leaves the site as it was.
extension NexusEngine {
    // The plan for the .env of now. It needs no query to a database server.
    struct UseNexusSetup {
        let site: Site
        let url: String
        let file: String
        let plan: UseNexusPlan
    }

    private static let changedNothing = "Nexus changed nothing."

    // A server that does not answer in this time counts as a server that does not run.
    private static let oldServerTimeout = 3

    // A failure gives nil, because the Databases section shows the problem of the probe already.
    func useNexusInfo(host: String) async -> UseNexusInfo? {
        guard let setup = try? await useNexusSetup(host: host) else {
            return nil
        }

        var others: [UseNexusDatabase] = []

        for part in setup.plan.otherDatabases {
            if let other = await useNexusDatabase(part, offersCopy: false) {
                others.append(other)
            }
        }

        return UseNexusInfo(
            host: setup.site.host,
            url: setup.url,
            appURL: setup.plan.appURL,
            appURLValue: setup.plan.appURLValue,
            database: await useNexusDatabase(setup.plan.database, offersCopy: true),
            otherDatabases: others,
            redis: setup.plan.redis
        )
    }

    // The action checks the old server and the instance of the request again. It does not query
    // the other instances.
    func useNexus(_ request: UseNexusRequest) async throws -> String {
        let host = request.host

        guard let setup = try await useNexusSetup(host: host) else {
            throw RuntimeError.unsupported("The .env of \(host) uses Nexus already. \(Self.changedNothing)")
        }

        let changedText = "The .env of \(host) or a server of Nexus changed after the sheet opened. Open \"Use Nexus…\" again. \(Self.changedNothing)"

        let others = request.others ?? [:]

        // The order of the keys does not matter for the .env.
        guard Set(setup.plan.changes(choosing: request.instance, others: others)) == Set(request.changes) else {
            throw RuntimeError.unsupported(changedText)
        }

        let part = setup.plan.database
        let choice = part?.choices.first { $0.server.id == request.instance }
        let otherServers = setup.plan.otherDatabases.compactMap { $0.choice(in: others)?.server.id }

        if request.copy {
            guard let part, let choice, let name = part.name else {
                throw RuntimeError.unsupported(changedText)
            }

            if await runningDatabaseExists(name, on: choice.server.id) == true {
                throw RuntimeError.unsupported(Self.existsText(name, on: choice.server))
            }

            guard await oldServer(part.source, database: name, clientOf: choice.server.id).holdsDatabase else {
                throw RuntimeError.unsupported("The old server of \(name) does not answer now. \(Self.changedNothing)")
            }
        }

        var step = UseNexusInfo.DatabaseStep.unchanged

        // The servers that the new keys point to must run, also without a database name.
        var started: Set<String> = []

        for id in [choice?.server.id].compactMap({ $0 }) + otherServers where !started.contains(id) {
            try await startForSetup(id)
            started.insert(id)
        }

        if let redis = setup.plan.redisServer, !setup.plan.redis.isEmpty {
            try await startForSetup(redis)
        }

        var copyNotice = ""

        // Nexus copies or makes only the database of the default connection.
        if let part, let choice, let name = part.name {
            let id = choice.server.id
            let exists = try await databaseExists(name, on: id)

            if request.copy {
                guard !exists else {
                    throw RuntimeError.unsupported(Self.existsText(name, on: choice.server))
                }

                copyNotice = try await copy(name, from: part.source, to: id).map { " \($0)" } ?? ""
                step = .copied
            } else if !exists, choice.server.kind.usesSQL {
                _ = try await createDatabase(name, on: .instance(id))
                step = .made
            }
        }

        // Each other connection gets its empty database too, so that the application finds it
        // (owner, 2026-11-30). Only the default connection gets a copy of the data.
        var madeOthers: [String] = []

        for other in setup.plan.otherDatabases {
            guard let otherChoice = other.choice(in: others), let name = other.name, otherChoice.server.kind.usesSQL else {
                continue
            }

            guard try await !databaseExists(name, on: otherChoice.server.id) else {
                continue
            }

            _ = try await createDatabase(name, on: .instance(otherChoice.server.id))
            madeOthers.append("\(name) on \(otherChoice.server.name)")
        }

        // The keys go into the state before the .env changes. Else a failed save of the state leaves
        // comment lines that "Use the old mail settings" would put back.
        try await stateStore.update { $0.useNexusKeys[host, default: []].formUnion(request.changes.map(\.key)) }

        // The user can change the .env during a long copy. So the change starts from the file of now.
        do {
            try Self.write(EnvRewrite.applyKeepingOldValues(to: try Self.envText(of: setup.file), changes: request.changes), to: setup.file)
        } catch {
            guard let choice, let name = part?.name, step != .unchanged else {
                throw error
            }

            let done = step == .copied ? "copied \(name) to \(choice.server.name)" : "made the empty database \(name) on \(choice.server.name)"
            throw RuntimeError.unsupported("Nexus \(done), but it could not write the .env. \(ErrorText.plain(error))")
        }

        let madeText = madeOthers.isEmpty ? "" : " Nexus also made the empty \(madeOthers.count == 1 ? "database" : "databases") \(EnglishList.joined(madeOthers))."

        return UseNexusInfo.doneMessage(database: part?.name, server: choice?.server.name, step: step, keys: request.changes.count) + madeText + copyNotice
    }

    private static func existsText(_ database: String, on server: UseNexusPlan.Server) -> String {
        "\(server.name) has a database \(database) already. \(changedNothing)"
    }

    // Returns what the server changed in the values.
    private func copy(_ database: String, from source: UseNexusPlan.Source, to instance: String) async throws -> String? {
        let server = DatabaseServer(host: source.host, port: source.port, account: source.account, socket: source.socket)

        do {
            return try await copyDatabase(DatabaseCopy(source: server, database: database, instance: instance, name: database)).notice
        } catch let stopped as TaskStopped {
            throw TaskStopped(description: "\(stopped.description) Nexus did not change the .env.")
        } catch {
            throw RuntimeError.unsupported("\(ErrorText.plain(error)) Nexus did not change the .env.")
        }
    }

    // An empty plan gives nil.
    func useNexusSetup(host: String) async throws -> UseNexusSetup? {
        let state = await stateStore.current()
        let (site, folder) = try laravelSite(host, in: state, else: Self.changedNothing)

        guard PHPProject.type(of: site) == .laravel else {
            throw RuntimeError.unsupported("\(host) is no Laravel application. \(Self.changedNothing)")
        }

        let file = try envFile(in: folder, of: host, else: Self.changedNothing)
        let text = try Self.envText(of: file)
        let configuration = try await shownConfiguration(of: site, folder: folder)
        var servers: [UseNexusPlan.Server] = []

        for address in try await databaseAddresses() {
            let tools = address.tools

            servers.append(UseNexusPlan.Server(
                id: tools.id,
                name: Self.instanceName(tools.kind, line: tools.runtime.line),
                kind: tools.kind,
                version: tools.runtime.version,
                port: address.port,
                socket: address.socket,
                account: try await account(of: tools)
            ))
        }

        var redisServers: [UseNexusPlan.RedisServer] = []

        for instance in try await redisInstances() {
            redisServers.append(UseNexusPlan.RedisServer(id: instance.id, port: instance.port, running: await supervisor.state(of: instance.id)?.isActive == true))
        }

        let url = Self.url(for: site.host, in: state)
        let input = UseNexusPlan.Input(
            envText: text,
            hosts: site.hosts,
            url: url,
            httpsPort: state.ports[ServiceCatalog.httpsPortKey] ?? 443,
            databaseServers: servers,
            redisServers: redisServers
        )
        let plan = UseNexusPlan(configuration: configuration, input: input)

        guard !plan.isEmpty else {
            return nil
        }

        return UseNexusSetup(site: site, url: url, file: file, plan: plan)
    }

    // The version of the old server orders the choices again. The client of the first choice
    // reads the old server, as a copy does. Only the default connection offers a copy.
    private func useNexusDatabase(_ part: UseNexusPlan.Database?, offersCopy: Bool) async -> UseNexusDatabase? {
        guard let part, let first = part.choices.first else {
            return nil
        }

        let old = await oldServer(part.source, database: part.name, clientOf: first.server.id)
        var choices: [UseNexusChoice] = []

        for choice in UseNexusPlan.ordered(part.choices, kind: part.source.kind, oldVersion: old.version) {
            let exists = await runningDatabaseExists(part.name, on: choice.server.id)

            choices.append(UseNexusChoice(
                instance: choice.server.id,
                name: choice.server.name,
                changes: choice.changes,
                databaseExists: exists,
                canCopy: offersCopy && old.holdsDatabase && exists != true && part.name != nil
            ))
        }

        return UseNexusDatabase(connection: part.connection, database: part.name, choices: choices)
    }

    // One query with the account of the .env and the client of the instance. No connection, a
    // refused account or an error gives no version, and Nexus then offers no copy. The data stays
    // on the old server.
    private func oldServer(_ source: UseNexusPlan.Source, database name: String?, clientOf id: String) async -> (version: String?, holdsDatabase: Bool) {
        let answers = source.socket.map { PortInspector.acceptsConnections(socket: $0) } ?? PortInspector.acceptsConnections(source.port)

        guard answers, let tools = await databaseRuntime(id) else {
            return (nil, false)
        }

        if tools.kind == .mongodb {
            return await oldMongoDB(source, database: name)
        }

        let endpoint = DatabaseEndpoint(host: source.host, port: source.port, account: source.account, socket: source.socket, connectTimeout: Self.oldServerTimeout)
        let sql = tools.kind.usesMySQLProtocol
            ? "SELECT VERSION(), (\(Self.countOfSchema(name ?? "")))"
            : "SELECT current_setting('server_version'), COUNT(*) FROM pg_database WHERE datname = \(PostgreSQLAccess.string(name ?? ""))"

        guard let (client, work) = try? preparedClient(tools, endpoint: endpoint) else {
            return (nil, false)
        }

        defer { try? FileManager.default.removeItem(at: work) }

        guard let row = try? await client.rows(sql).first, row.count == 2 else {
            return (nil, false)
        }

        return (row[0], row[1] == "1")
    }

    // A stopped instance gives nil. nexusd starts it and checks again before the change.
    func runningDatabaseExists(_ name: String?, on id: String) async -> Bool? {
        guard let name, await supervisor.state(of: id)?.isActive == true else {
            return nil
        }

        return try? await databaseExists(name, on: id)
    }

    // The own client of Nexus reads the old MongoDB, with a login only when the old account has a
    // password.
    private func oldMongoDB(_ source: UseNexusPlan.Source, database name: String?) async -> (version: String?, holdsDatabase: Bool) {
        let account = source.account.password.isEmpty ? nil : source.account

        guard let connection = try? await MongoDBConnection.connect(port: source.port, account: account, timeout: TimeInterval(Self.oldServerTimeout)) else {
            return (nil, false)
        }

        let server = MongoDBServer(connection)
        let version = try? await server.version()
        let databases = (try? await server.databases().map(\.name)) ?? []
        await connection.disconnect()

        return (version, name.map(databases.contains) ?? false)
    }

    private func databaseExists(_ name: String, on id: String) async throws -> Bool {
        if let tools = await databaseRuntime(id), tools.kind == .mongodb {
            return try await !withMongoDB(tools) { try await $0.collections(of: name) }.isEmpty
        }

        let (_, client, work) = try await runningClient(id)
        defer { try? FileManager.default.removeItem(at: work) }

        return try await client.exists(name)
    }
}
