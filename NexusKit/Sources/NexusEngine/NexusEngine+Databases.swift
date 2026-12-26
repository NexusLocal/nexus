import Foundation
import NexusConfig
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSQL
import NexusSupervisor
import Synchronization

// The client reads a dump into the server, and dump writes one. MongoDB has both in the package
// mongodb-tools.
struct DatabaseTools {
    let id: String
    let kind: DatabaseKind
    let runtime: InstalledRuntime
    var mongoDBTools: URL? = nil

    var client: URL {
        switch kind {
        case .mysql: bin("mysql")
        case .mariadb: bin("mariadb")
        case .postgresql: bin("psql")
        case .mongodb: mongoDBTool("mongorestore")
        }
    }

    var dump: URL {
        switch kind {
        case .mysql: bin("mysqldump")
        case .mariadb: bin("mariadb-dump")
        case .postgresql: bin("pg_dump")
        case .mongodb: mongoDBTool("mongodump")
        }
    }

    func bin(_ name: String) -> URL {
        runtime.folder.appending(path: "bin/\(name)")
    }

    func mongoDBTool(_ name: String) -> URL {
        (mongoDBTools ?? runtime.folder).appending(path: "bin/\(name)")
    }
}

// MySQL, MariaDB and PostgreSQL (step 5).
extension NexusEngine {
    static func isDatabaseService(_ id: String) -> Bool {
        DatabaseKind.allCases.contains { id.hasPrefix("\($0.rawValue)-") }
    }

    func databaseRuntime(_ id: String) async -> DatabaseTools? {
        guard Self.isDatabaseService(id) else {
            return nil
        }

        return await databaseRuntimes().first { $0.id == id }
    }

    func databaseRuntimes() async -> [DatabaseTools] {
        await serviceRuntimes().compactMap { runtime in
            guard let kind = ServiceCatalog.databaseKind(of: runtime), let id = catalog.serviceID(for: runtime) else {
                return nil
            }

            let mongoDBTools = kind == .mongodb ? paths.runtime(MongoDBToolsPackage.name, line: MongoDBToolsPackage.line) : nil
            return DatabaseTools(id: id, kind: kind, runtime: runtime, mongoDBTools: mongoDBTools)
        }
    }

    func port(of tools: DatabaseTools) async throws -> Int {
        try await ports(for: tools.runtime)[tools.id] ?? tools.kind.standardPort
    }

    func socketPath(of tools: DatabaseTools, port: Int) -> String {
        paths.databaseSocket(tools.kind, line: tools.runtime.line, port: port).path(percentEncoded: false)
    }

    // Each instance with the port and the socket file that a site can use to reach it.
    func databaseAddresses() async throws -> [(tools: DatabaseTools, port: Int, socket: String)] {
        var all: [(tools: DatabaseTools, port: Int, socket: String)] = []

        for tools in await databaseRuntimes() {
            let port = try await port(of: tools)
            all.append((tools, port, socketPath(of: tools, port: port)))
        }

        return all
    }

    func databaseInstances() async throws -> [DatabaseInstance] {
        var all: [DatabaseInstance] = []

        for tools in await databaseRuntimes() {
            all.append(DatabaseInstance(
                id: tools.id,
                kind: tools.kind,
                version: tools.runtime.version,
                port: try await port(of: tools),
                account: try await account(of: tools),
                running: await supervisor.state(of: tools.id)?.isActive == true,
                dataFolder: catalog.dataFolder(for: tools.runtime).path(percentEncoded: false)
            ))
        }

        return all.sorted { $0.id < $1.id }
    }

    // A new instance gets its data folder before its first start, because MySQL needs longer for
    // it than a start may take. The initialization writes into a folder next to the data folder
    // and moves it into place only when it succeeds. So a failed one leaves nothing that blocks
    // the next try.
    func prepareDatabase(_ tools: DatabaseTools) async throws {
        if tools.kind == .mongodb {
            try await prepareMongoDB(tools)
            return
        }

        let line = tools.runtime.line
        let socket = paths.databaseSocket(tools.kind, line: line, port: try await port(of: tools))

        try SocketError.checkPath(socket)
        try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true)

        if tools.kind.usesMySQLProtocol {
            try UserConfigFile.writeIfMissing(DatabaseConfig.initialMyCnf, to: paths.databaseConfig(tools.kind, line: line))
        }

        let data = catalog.dataFolder(for: tools.runtime)
        if Self.holdsDatabase(data, kind: tools.kind) {
            return
        }

        let contents = (try? FileManager.default.contentsOfDirectory(atPath: data.path(percentEncoded: false))) ?? []
        guard contents.filter({ $0 != ".DS_Store" }).isEmpty else {
            throw RuntimeError.unsupported("\(data.path(percentEncoded: false)) has files, but no \(tools.kind.displayName) data. Move the folder away. Nexus then makes a new data folder at the next start.")
        }

        let staging = paths.data.appending(path: ".\(tools.id).new", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: paths.data, withIntermediateDirectories: true)

        let account = try await account(of: tools)
        let output: CommandOutput
        do {
            output = try await initialize(tools, into: staging, account: account)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw RuntimeError.unsupported("Nexus could not make the data folder of \(tools.kind.displayName) \(line). \(ErrorText.plain(error))")
        }

        try? FileManager.default.removeItem(at: data)
        try FileManager.default.moveItem(at: staging, to: data)
        try await stateStore.update { $0.databaseAccounts[tools.id] = account }

        writeToLog(of: tools.id, output.standardOutput + output.standardError)
    }

    static func holdsDatabase(_ folder: URL, kind: DatabaseKind) -> Bool {
        let marker = switch kind {
        case .mysql, .mariadb: "mysql"
        case .postgresql: "PG_VERSION"
        case .mongodb: "WiredTiger"
        }

        return FileManager.default.fileExists(atPath: folder.appending(path: marker).path(percentEncoded: false))
    }

    // Each way ends with the account on 127.0.0.1 (D35). A file with the password lives only
    // during the initialization. PostgreSQL cannot have an empty password. So a connection over
    // TCP needs no password when the account has none.
    private func initialize(_ tools: DatabaseTools, into folder: URL, account: DatabaseAccount) async throws -> CommandOutput {
        let secret = paths.run.appending(path: ".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: secret) }

        // The servers delete the temporary tables of the running servers in a shared folder.
        let temporaryFolder = paths.run.appending(path: ".\(UUID().uuidString).tmp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporaryFolder) }

        let environment = ["TMPDIR": temporaryFolder.path(percentEncoded: false)]
        let datadir = folder.path(percentEncoded: false)

        switch tools.kind {
        case .mysql:
            try Self.writePrivate(DatabaseConfig.mysqlInitSQL(account: account), to: secret)
            return try await CommandRunner.run(Command(
                executable: tools.bin("mysqld"),
                arguments: [
                    "--no-defaults",
                    "--basedir=\(tools.runtime.folder.path(percentEncoded: false))",
                    "--datadir=\(datadir)",
                    "--initialize-insecure",
                    "--init-file=\(secret.path(percentEncoded: false))",
                ],
                environment: environment,
                workingDirectory: tools.runtime.folder
            ))
        case .mariadb:
            // The script breaks on the space in "Application Support", so it runs in the package
            // folder with --basedir=. The data folder may have a space.
            try Self.writePrivate(DatabaseConfig.mariadbInitSQL(account: account), to: secret)
            return try await CommandRunner.run(Command(
                executable: tools.runtime.folder.appending(path: "scripts/mariadb-install-db"),
                arguments: [
                    "--no-defaults",
                    "--basedir=.",
                    "--datadir=\(datadir)",
                    "--auth-root-authentication-method=normal",
                    "--skip-test-db",
                    "--extra-file=\(secret.path(percentEncoded: false))",
                ],
                environment: environment,
                workingDirectory: tools.runtime.folder
            ))
        case .postgresql:
            var arguments = [
                "-D", datadir,
                "-U", account.user,
                "--auth-local=trust",
                "--auth-host=\(PostgreSQLAccess.hostMethod(for: account))",
                "--encoding=UTF8",
                "--locale=en_US.UTF-8",
            ]

            if !account.password.isEmpty {
                try Self.writePrivate("\(account.password)\n", to: secret)
                arguments.append("--pwfile=\(secret.path(percentEncoded: false))")
            }

            // PostgreSQL 15 is the first version that can sort with ICU.
            if !VersionLine.isOlder(tools.runtime.line, than: "15") {
                arguments += ["--locale-provider=icu", "--icu-locale=en-US"]
            }

            return try await CommandRunner.run(Command(executable: tools.bin("initdb"), arguments: arguments, workingDirectory: tools.runtime.folder))
        case .mongodb:
            throw RuntimeError.unsupported("mongod makes its data folder at its first start.")
        }
    }

    static func writePrivate(_ contents: String, to file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: Data(contents.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write \(file.path(percentEncoded: false)).")
        }
    }
}

// Copying a database from another server (D37). Nexus only reads the other server. It changes only
// the database in its own instance.
extension NexusEngine {
    struct DatabaseCopyResult {
        let message: String
        // What the server changed in the values.
        var notice: String?

        var text: String {
            [message, notice].compactMap { $0 }.joined(separator: "\n")
        }

        var response: NexusResponse {
            notice == nil ? .done(message: text) : .doneWithNotice(message: text)
        }
    }

    // A replace first saves a restore point of the old database, as the import of a dump file does.
    func copyDatabase(_ request: DatabaseCopy) async throws -> DatabaseCopyResult {
        guard let tools = await databaseRuntime(request.instance) else {
            throw RuntimeError.unsupported("Nexus has no database instance \(request.instance). See: nexus db list")
        }

        if tools.kind == .mongodb {
            return DatabaseCopyResult(message: try await copyMongoDB(request, tools: tools))
        }

        let database = try DatabaseName.validated(request.database)
        let name = try DatabaseName.validated(request.name ?? request.database)
        let port = try await connectionPort(of: tools)
        let source = DatabaseEndpoint(host: request.source.host, port: request.source.port ?? tools.kind.standardPort, account: request.source.account, socket: request.source.socket)
        let target = DatabaseEndpoint(host: "127.0.0.1", port: port, account: try await account(of: tools))

        // A socket ignores the port. So only the socket file of the instance is the instance.
        let targetSocket = socketPath(of: tools, port: port)
        let isTarget = source.socket.map { RealPath.trimmed($0) == targetSocket } ?? (source.isLocal && source.port == port)

        if isTarget, database == name {
            throw RuntimeError.unsupported("\(database) cannot be copied onto itself. Give the copy another name with --as.")
        }

        let copyTarget = try reserveCopyTarget(name, on: request.instance, for: "copy")
        defer { copyTargets.remove(copyTarget) }

        if await supervisor.state(of: request.instance)?.isActive != true {
            _ = try await serialWeb { try await self.start(request.instance) }
        }

        let work = paths.run.appending(path: ".copy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }

        let copier = DatabaseCopier(tools: tools, source: source, target: target, work: work, command: try? dumpFilterCommand())
        try copier.prepare()

        // The other server must answer before Nexus drops anything, so a wrong name or a
        // stopped server does not cost the old copy.
        let create = try await copier.createStatement(for: database, as: name)
        let replaces = try await copier.exists(name)

        if replaces, !request.replace {
            throw DatabaseTargetExists(description: "\(request.instance) has a database \(name) already. Add --replace to drop it and copy it again, or give the copy another name with --as.")
        }

        var savedText = ""

        if replaces {
            try await copier.checkForeignKeys(to: name)
            savedText = try await saveBeforeReplacing(name, on: .instance(request.instance), with: database)
            try await copier.drop(name)
        }

        let task = TaskWork.copyDatabase(database: database, instance: request.instance, name: name)
        let stopped = replaces
            ? "The copy of \(database) stopped. \(request.instance) has no database \(name) now, because the copy dropped the old one first.\(savedText)"
            : "The copy of \(database) stopped. \(request.instance) has no database \(name)."
        let copied = try await runTask(task, stopped: { stopped }) { progress in
            let estimating = copier.estimate(database, into: progress)
            defer { estimating.cancel() }

            return try await copier.copy(database, as: name, create: create, progress: progress)
        }

        let tables = Count.text(copied.tables, "table")
        let views = Count.text(copied.views, "view")
        let contents = copied.views > 0 ? "\(tables) and \(views)" : tables

        let message = """
            \(database) is copied from \(source.address) to \(request.instance) as \(name), with \(contents).\(savedText)
            Connect to port \(port) on 127.0.0.1 with the user \(target.account.user) and \(target.account.password.isEmpty ? "no password" : "the password \(target.account.password)").
            """

        return DatabaseCopyResult(message: message, notice: copied.notice)
    }

    // For work inside one server.
    func copier(on client: DatabaseClient, work: URL) throws -> DatabaseCopier {
        let copier = DatabaseCopier(tools: client.tools, source: client.endpoint, target: client.endpoint, work: work, command: try? dumpFilterCommand())
        try copier.prepare()
        return copier
    }

    // The checks and the insert have no wait between them. So two requests on the actor cannot both
    // pass. The caller removes the target that this returns.
    func reserveCopyTarget(_ name: String, on instance: String, for work: String) throws -> String {
        let target = "\(instance) \(name)"

        guard !copyTargets.contains(target) else {
            throw RuntimeError.unsupported("A copy into \(name) on \(instance) runs already. Wait until it ends, or stop it.")
        }

        guard !updatingServices.contains(instance) else {
            throw RuntimeError.unsupported("Nexus updates \(instance) now. Start the \(work) after the update.")
        }

        copyTargets.insert(target)
        return target
    }

    func copyRuns(into instance: String) -> Bool {
        copyTargets.contains { $0.hasPrefix("\(instance) ") }
    }
}

// The copy stopped before it wrote anything, because a database has its name already.
struct DatabaseTargetExists: Error, CustomStringConvertible {
    let description: String
}

// A socket file wins over the host and the port. Only the clients of MySQL and MariaDB read it.
// connectTimeout is the time in seconds that the client waits for a connection. nil keeps the
// default of the client.
struct DatabaseEndpoint {
    let host: String
    let port: Int
    let account: DatabaseAccount
    var socket: String? = nil
    var connectTimeout: Int? = nil

    var isLocal: Bool {
        WorkspaceEnvPlan.localHosts.contains(host.lowercased())
    }

    var address: String {
        socket ?? "\(host):\(port)"
    }
}

// The steps of one copy. MySQL and MariaDB get the passwords in option files and PostgreSQL in
// the environment, so no password shows in the process list.
struct DatabaseCopier {
    let tools: DatabaseTools
    // The program nexus of this build loads and packs a dump faster. Without it, the client of the
    // server and gzip do the work.
    private let command: URL?
    private let work: URL
    private let sourceClient: DatabaseClient
    private let targetClient: DatabaseClient

    init(tools: DatabaseTools, source: DatabaseEndpoint, target: DatabaseEndpoint, work: URL, command: URL?) {
        self.tools = tools
        self.command = command
        self.work = work
        sourceClient = DatabaseClient(tools: tools, endpoint: source, options: work.appending(path: "source.cnf"))
        targetClient = DatabaseClient(tools: tools, endpoint: target, options: work.appending(path: "target.cnf"))
    }

    private var source: DatabaseEndpoint { sourceClient.endpoint }
    private var target: DatabaseEndpoint { targetClient.endpoint }
    private var kind: DatabaseKind { tools.kind }

    func prepare() throws {
        try sourceClient.prepare()
        try targetClient.prepare()
    }

    func exists(_ name: String) async throws -> Bool {
        try await targetClient.exists(name)
    }

    // Before the save and the drop of a database of the user.
    func checkForeignKeys(to name: String) async throws {
        try await targetClient.checkForeignKeys(to: name)
    }

    // An open transaction of another client makes a drop wait, by default for a year. A removal and
    // each setup that waits for it must end with an error.
    func drop(_ name: String) async throws {
        let sql = kind.usesMySQLProtocol
            ? "SET SESSION lock_wait_timeout = 60; DROP DATABASE \(DatabaseConfig.identifier(name, kind: kind))"
            : "DROP DATABASE \(DatabaseConfig.identifier(name, kind: kind)) WITH (FORCE)"

        try await query(.target, sql)
    }

    // A stop during the create ends its client, but the server still makes the database. A drop at
    // once found nothing, and PostgreSQL then made the empty database after it. So the drop waits
    // until the server runs no create with this statement, for at most 30 s. The server can show
    // the statement a moment after it got it, so the first check comes after 0.2 s.
    private func dropAfterTheCreate(_ name: String, create: String) async {
        let deadline = ContinuousClock.now + .seconds(30)

        try? await Task.sleep(for: .milliseconds(200))

        while ContinuousClock.now < deadline, (try? await createRuns(create)) == true {
            try? await Task.sleep(for: .milliseconds(100))
        }

        if (try? await exists(name)) == true {
            try? await drop(name)
        }
    }

    private func createRuns(_ create: String) async throws -> Bool {
        let statement = "'\(create.replacing("'", with: "''"))'"
        let sql = kind.usesMySQLProtocol
            ? "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE INFO = \(statement)"
            : "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' AND query = \(statement)"

        return try await query(.target, sql) != "0"
    }

    struct Copied {
        let tables: Int
        let views: Int
        // What the user must know: the views that the copy does not have, and the values that changed.
        let notice: String?
    }

    // Returns the number of tables and views in the copy. A copy that fails or stops is dropped,
    // so no half database stays behind. The drop runs in a task of its own, because a stopped
    // task stops each program that it starts. A create that fails drops nothing, because the
    // database with that name is then not the copy. A create that stops can be done already.
    func copy(_ database: String, as name: String, create: String, progress: TaskProgress? = nil) async throws -> Copied {
        var created = false
        var notice: String?

        do {
            try await query(.target, create)
            created = true

            var convertsFromMariaDB = false

            if kind == .mysql {
                convertsFromMariaDB = try await sourceIsMariaDB()
            }

            let brokenViews = kind.usesMySQLProtocol ? try await MySQLPoint.brokenViews(of: database, on: sourceClient) : []
            let client = restoreCommand(name, filter: convertsFromMariaDB ? DatabaseConfig.mariadbToMySQLFilter : nil)

            let changedValues = try await load(dumpCommand(database, without: brokenViews), into: name, convertsFromMariaDB: convertsFromMariaDB, client: client) { dumpObserver(progress) }
            let notices = [MySQLPoint.notice(ofBrokenViews: brokenViews, database: database, result: "the copy"), changedValues].compactMap { $0 }
            notice = notices.isEmpty ? nil : notices.joined(separator: " ")
        } catch {
            if created {
                await Task { try? await drop(name) }.value
            } else if error is CancellationError {
                await Task { await dropAfterTheCreate(name, create: create) }.value
            }

            throw error
        }

        // The copy is complete here. So a stop does not stop the count.
        let counts = try await Task { try await query(.target, countStatement, database: name) }.value
            .split(separator: "\t")
            .compactMap { Int($0) }
        return Copied(tables: counts.first ?? 0, views: counts.dropFirst().first ?? 0, notice: notice)
    }

    // The database must be empty. Returns what the server changed in the values. A dump of PostgreSQL is
    // an archive here, and pg_restore knows its end.
    private func load(_ reader: Command, into name: String, convertsFromMariaDB: Bool, client: Command, observer: () -> (@Sendable (Data) -> Void)?) async throws -> String? {
        guard kind.usesMySQLProtocol else {
            try await CommandRunner.pipe(reader, into: client, observer: observer())
            return nil
        }

        guard let command else {
            try await DumpEnd.pipe(reader, into: client, observer: observer())
            return nil
        }

        let loader = MySQLLoad(command: command, tools: tools, client: targetClient, work: work, convertsFromMariaDB: convertsFromMariaDB)
        return try await loader.run(reader, into: name, fallback: client, observer: observer)
    }

    // MySQL and MariaDB: the copy gets the character set and the collation of the original. The
    // query also checks that the other server answers and has the database.
    func createStatement(for database: String, as name: String) async throws -> String {
        let identifier = DatabaseConfig.identifier(name, kind: kind)

        do {
            guard kind.usesMySQLProtocol else {
                try await query(.source, "SELECT 1", database: database)
                return "CREATE DATABASE \(identifier) TEMPLATE template0"
            }

            return "CREATE DATABASE \(identifier) \(try await characterSet(of: database))"
        } catch let error as CommandError {
            throw RuntimeError.unsupported("Nexus cannot read \(database) on \(source.address). \(ErrorText.plain(error))")
        }
    }

    private func characterSet(of database: String) async throws -> String {
        let settings = try await query(.source, "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(database)'")
            .split(separator: "\t")
            .map(String.init)

        guard settings.count == 2 else {
            throw RuntimeError.unsupported("The server on \(source.address) has no database \(database).")
        }

        return "CHARACTER SET \(settings[0]) COLLATE \(kind == .mysql ? DatabaseConfig.mysqlCollation(settings[1]) : settings[1])"
    }

    private func sourceIsMariaDB() async throws -> Bool {
        try await query(.source, "SELECT VERSION()").contains("MariaDB")
    }

    // The size of the data of the tables on the other server and their number, for the
    // progress of the copy. The indexes are left out, because a dump has no index data.
    func estimate(_ database: String) async throws -> (bytes: Int64, tables: Int) {
        let answer = kind.usesMySQLProtocol
            ? try await sourceClient.queryWithCurrentSizes("SELECT COALESCE(SUM(DATA_LENGTH), 0), COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(database)' AND TABLE_TYPE = 'BASE TABLE'")
            : try await query(.source, "SELECT COALESCE(SUM(pg_table_size(c.oid)), 0), COUNT(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'", database: database)

        let values = answer.split(separator: "\t").map(String.init)
        guard values.count == 2, let bytes = Int64(values[0]), let tables = Int(values[1]) else {
            throw RuntimeError.unsupported("Nexus cannot read the size of \(database): \(answer)")
        }

        return (bytes, tables)
    }

    // The estimate runs next to the work. So the work does not wait for it.
    func estimate(_ database: String, into progress: TaskProgress) -> Task<Void, Never> {
        Task {
            guard let estimate = try? await estimate(database) else {
                return
            }

            progress.update { values in
                values.total = estimate.bytes
                values.tableCount = estimate.tables
            }
        }
    }

    private var countStatement: String {
        kind.usesMySQLProtocol
            ? "SELECT COUNT(TABLE_TYPE = 'BASE TABLE' OR NULL), COUNT(TABLE_TYPE = 'VIEW' OR NULL) FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()"
            : "SELECT COUNT(*) FILTER (WHERE table_type = 'BASE TABLE'), COUNT(*) FILTER (WHERE table_type = 'VIEW') FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog', 'information_schema')"
    }

    // The dump gets its name only when it is complete. So a dump that stops leaves no file that looks
    // like a dump. The text dump of MySQL and MariaDB does not hold the character set of the database.
    // So a first line sets it in the database of the restore. The bytes before gzip compare with the
    // size of the tables, so the progress works as for a copy.
    func dump(_ database: String, to file: URL, progress: TaskProgress? = nil) async throws {
        if let command, kind.usesMySQLProtocol {
            try await MySQLPoint(tools: tools, client: sourceClient, command: command, work: work).dump(database, to: file, observer: dumpObserver(progress))
            return
        }

        if let command {
            try await DumpFile.write(dumpCommand(database), plan: DumpPackPlan(), command: command, to: file, observer: dumpObserver(progress)) {
                DumpFile.quietText(tools.dump.lastPathComponent, database: database)
            }
            return
        }

        let partial = file.deletingLastPathComponent().appending(path: "\(file.lastPathComponent).partial")
        defer { try? FileManager.default.removeItem(at: partial) }

        guard FileManager.default.createFile(atPath: partial.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RuntimeError.unsupported("Nexus cannot write \(partial.path(percentEncoded: false)).")
        }

        let compressor = kind.usesMySQLProtocol
            ? Command(executable: URL(filePath: "/bin/sh"), arguments: ["-c", #"{ printf '%s\n' "$1"; cat; } | /usr/bin/gzip"#, "sh", "ALTER DATABASE \(try await characterSet(of: database));"])
            : Command(executable: URL(filePath: "/usr/bin/gzip"))

        try await CommandRunner.pipe(dumpCommand(database), into: compressor, writingTo: partial, observer: dumpObserver(progress))
        try FileManager.default.moveItem(at: partial, to: file)
    }

    // A load that starts again counts from the begin.
    private func dumpObserver(_ progress: TaskProgress?) -> (@Sendable (Data) -> Void)? {
        guard let progress else {
            return nil
        }

        progress.update { values in
            values.completed = 0
            values.table = nil
            values.tableNumber = nil
        }

        let watcher = DumpWatcher(progress: progress, namesTables: kind.usesMySQLProtocol)
        return { watcher.read($0) }
    }

    // nexus db restore also takes a path to a dump of the user. A USE line or a CREATE DATABASE
    // line in such a dump would write into another database of the instance. So the filter of
    // the WordPress import removes them.
    // Returns what the server changed in the values.
    @discardableResult
    func restore(_ file: URL, as name: String) async throws -> String? {
        let reader = Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: ["-dc", file.path(percentEncoded: false)])
        let identifier = DatabaseConfig.identifier(name, kind: kind)

        try await query(.target, kind.usesMySQLProtocol ? "CREATE DATABASE \(identifier)" : "CREATE DATABASE \(identifier) TEMPLATE template0")

        do {
            let client = restoreCommand(name, filter: NexusEngine.importFilter(prefix: nil, toMySQL: kind == .mysql))
            return try await load(reader, into: name, convertsFromMariaDB: kind == .mysql, client: client) { nil }
        } catch {
            await Task { try? await drop(name) }.value
            throw error
        }
    }

    private func dumpCommand(_ database: String, without views: [String] = []) -> Command {
        guard kind.usesMySQLProtocol else {
            return Command(
                executable: tools.dump,
                // Without compression, the bytes of the dump compare with the size of the tables.
                arguments: ["-h", source.host, "-p", String(source.port), "-U", source.account.user, "-d", database, "-Fc", "-Z", "0", "--no-owner", "--no-privileges"],
                environment: ["PGPASSWORD": source.account.password]
            )
        }

        return Command(executable: tools.dump, arguments: MySQLPoint.dumpArguments(for: sourceClient, of: database, without: views) + [database])
    }

    private func restoreCommand(_ name: String, filter: String? = nil) -> Command {
        guard kind.usesMySQLProtocol else {
            return Command(
                executable: tools.bin("pg_restore"),
                arguments: ["-h", target.host, "-p", String(target.port), "-U", target.account.user, "-d", name, "--no-owner", "--no-privileges"],
                environment: ["PGPASSWORD": target.account.password]
            )
        }

        return targetClient.loadCommand(into: name, filter: filter)
    }

    private enum Side {
        case source
        case target
    }

    @discardableResult
    private func query(_ side: Side, _ sql: String, database: String? = nil) async throws -> String {
        try await (side == .source ? sourceClient : targetClient).query(sql, database: database)
    }
}

// Counts the bytes of a dump for the progress of a copy. A dump of MySQL or MariaDB starts each
// table with a comment line that names it. A part of the dump can end inside that line. So the
// watcher keeps the end of each part for the next one.
final class DumpWatcher: Sendable {
    private static let marker = Data("\n-- Table structure for table `".utf8)
    private static let kept = marker.count + 256

    private let progress: TaskProgress
    private let namesTables: Bool
    private let rest = Mutex(Data())

    init(progress: TaskProgress, namesTables: Bool) {
        self.progress = progress
        self.namesTables = namesTables
    }

    func read(_ part: Data) {
        guard namesTables else {
            progress.update { $0.completed += Int64(part.count) }
            return
        }

        let tables = rest.withLock { rest in
            let data = rest + part
            var tables: [String] = []
            var searchFrom = data.startIndex
            var keepFrom = max(data.startIndex, data.endIndex - Self.kept)

            while let marker = data.range(of: Self.marker, in: searchFrom..<data.endIndex) {
                guard let end = data[marker.upperBound...].firstIndex(of: UInt8(ascii: "`")) else {
                    keepFrom = min(keepFrom, marker.lowerBound)
                    break
                }

                tables.append(String(decoding: data[marker.upperBound..<end], as: UTF8.self))
                searchFrom = end
            }

            rest = Data(data[max(keepFrom, searchFrom)...])
            return tables
        }

        progress.update { values in
            values.completed += Int64(part.count)

            guard let last = tables.last else {
                return
            }

            values.table = last
            values.tableNumber = (values.tableNumber ?? 0) + tables.count
        }
    }
}
