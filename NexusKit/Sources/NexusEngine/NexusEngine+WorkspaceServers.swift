import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime
import NexusSupervisor
import NexusWorkspaces

// A complete workspace server with its owner, its instance and its form for the gate of its port. A
// removal counts as a workspace that runs, because its dump needs the server.
struct WorkspaceServerEntry: Sendable {
    let owner: String
    let workspace: String
    let server: WorkspaceDatabaseServer
    let tools: DatabaseTools
    let gated: GatedServer
    let isStopped: Bool
}

// The database servers of the workspaces (D66). Each workspace gets one server for each instance
// that its application uses, on an APFS clone of the data folder of that instance. So a large
// database costs no time and almost no disk, and the database names stay the same. These servers
// have no place in the service list. They run as programs, because they come and go with a
// workspace. They run in each state of a workspace, because a setup needs them and a removal needs
// them for its dump. They do not run while the workspace is stopped (owner, 2026-11-15).
extension NexusEngine {
    // The instance of each port that the plan names.
    func serverInstances(of plan: WorkspaceEnvPlan) async throws -> [(tools: DatabaseTools, mainPort: Int)] {
        var instances: [(tools: DatabaseTools, mainPort: Int)] = []
        let runtimes = await databaseRuntimes()

        for mainPort in plan.serverPorts {
            var found: DatabaseTools?

            for tools in runtimes where try await port(of: tools) == mainPort {
                found = tools
                break
            }

            guard let found else {
                throw RuntimeError.unsupported("Nexus has no database instance on port \(mainPort).")
            }

            instances.append((found, mainPort))
        }

        return instances
    }

    // The server of a workspace after its start. isNewClone tells that this setup made the clone.
    struct StartedServer {
        let server: WorkspaceDatabaseServer
        let isNewClone: Bool
    }

    // The server of a workspace for one instance, in a task of the start of a setup (issues #24 and
    // #25): the clone of the instance and the start of the server. It does not wait until the
    // server takes connections.
    // A second setup keeps a finished clone, because that clone holds the data of the workspace. A
    // clone that did not end is no use, so it gets a new run. Returns nil when the instance has no
    // data and the application does not need it.
    func startServer(of tools: DatabaseTools, port: Int, databases: [WorkspaceDatabase], workspace: String, key: String) async throws -> StartedServer? {
        let owner = Self.serverStepOwner(key: key, workspace: workspace)
        var server = await record(workspace, key: key)?.servers.first { $0.instance == tools.id }

        if let known = server, !known.isComplete || !FileManager.default.fileExists(atPath: known.folder) {
            try await discard(known, workspace: workspace, key: key)
            server = nil
        }

        let isNewClone = server == nil

        if server == nil {
            guard Self.holdsDatabase(catalog.dataFolder(for: tools.runtime), kind: tools.kind) else {
                if databases.contains(where: \.isDefault) {
                    throw RuntimeError.unsupported("\(tools.id) has no data. Import a database, and then retry.")
                }

                return nil
            }

            server = try await cloneInstance(tools, port: port, workspace: workspace, key: key)
        }

        guard let server else {
            return nil
        }

        try await timed(Self.recordSaveStep, owner: owner) {
            try await updateRecord(of: workspace, key: key) { record in
                let others = record.databases.filter { $0.instance != tools.id }

                record.databases = others + databases.map { WorkspaceDatabaseCopy(instance: tools.id, name: $0.name) }
            }
        }

        await timed("the sync of the programs", owner: owner) { await syncBackgroundProcesses().value }
        return StartedServer(server: server, isNewClone: isNewClone)
    }

    // The rest of the work for that server, in the rest of a setup: the wait for the server and the
    // work in its databases. With emptying, each database of the application on the clone is made
    // again without tables, one time for each server.
    // The dump comes only when the server loads it. So a workspace that has its data needs neither
    // the file nor its check. A WordPress dump goes through the filter of its links. The tables that
    // the filter did not change go into the record before the server counts as done, so WP-CLI
    // changes them also after a stop of nexusd.
    func finishServer(_ started: StartedServer, of tools: DatabaseTools, databases: [WorkspaceDatabase], workspace: String, key: String, emptying: Bool, dump: WorkspaceDumpSource?, owner: String) async throws -> WorkspaceLinks? {
        let server = started.server
        let isNewClone = started.isNewClone

        try await waitForServer(tools, port: server.port)

        // A MongoDB database exists from its first write. So a database of the application that is
        // not there gives no error (owner, 2026-11-23). Only WordPress has a dump, and it has no
        // MongoDB.
        guard tools.kind != .mongodb else {
            if emptying, await record(workspace, key: key)?.emptiedServers.contains(server.folder) != true {
                try await emptyMongoDBDatabases(databases.map(\.name), port: server.port, account: server.account)
                try await markEmptied(server, workspace: workspace, key: key)
            }

            return nil
        }

        let (client, work) = try serverClient(tools, server)
        defer { try? FileManager.default.removeItem(at: work) }

        guard !emptying else {
            let emptied = await record(workspace, key: key)?.emptiedServers.contains(server.folder) == true

            guard !emptied else {
                return nil
            }

            try await emptyDatabases(databases.map(\.name), tools: tools, client: client)

            // The server counts as done only after the dump. So a retry after a failed load empties
            // the database again and loads the whole dump.
            var links: WorkspaceLinks?

            if let dump, let main = databases.first(where: \.isDefault) {
                let source = try await dump()
                let report = try await loadWorkspaceDump(source.file, into: try DatabaseName.validated(main.name), tools: tools, client: client, owner: owner, links: source.links?.plan)

                if let report, let dumpLinks = source.links {
                    let changed = WorkspaceLinks(from: dumpLinks.fallbackURLs, to: dumpLinks.to, network: false, done: report.uncertainTables.isEmpty, tables: report.uncertainTables)
                    links = changed

                    try await updateRecord(of: workspace, key: key) { record in
                        record.links = changed
                    }
                }
            }

            try await markEmptied(server, workspace: workspace, key: key)
            return links
        }

        // A missing database of another connection does not matter, because the main site does not
        // have it either.
        for database in databases where database.isDefault {
            guard try await client.exists(try DatabaseName.validated(database.name)) else {
                guard isNewClone else {
                    throw RuntimeError.unsupported("The database server of this workspace has no database \(database.name). Create it on that server, or remove the workspace.")
                }

                try await discard(server, workspace: workspace, key: key)
                throw RuntimeError.unsupported("\(tools.id) has no database \(database.name). Import it, and then retry.")
            }
        }

        return nil
    }

    // A new clone without the database of the application holds no work of the user, and a retry
    // after an import must get a new clone with that database. An older clone can hold that work in
    // its other databases, so it stays. A removal then writes its dump.
    // A spare clone of the instance can be from the same moment as the clone that goes, for example
    // from before an import. So the spares of the instance go too, and the new clone needs a freeze.
    private func discard(_ server: WorkspaceDatabaseServer, workspace: String, key: String) async throws {
        discardSpareClones(of: server.instance)

        try await updateRecord(of: workspace, key: key) { record in
            record.servers.removeAll { $0 == server }
            record.databases.removeAll { $0.instance == server.instance }
        }

        await syncBackgroundProcesses().value
        try? await Self.removeClone(of: server)
    }

    // The record names the clone before it starts. So a stop of nexusd loses no folder.
    private func cloneInstance(_ tools: DatabaseTools, port: Int, workspace: String, key: String) async throws -> WorkspaceDatabaseServer? {
        guard !updatingServices.contains(tools.id) else {
            throw RuntimeError.unsupported(Self.updateText(tools.id))
        }

        let folder = paths.workspaceData
            .appending(path: "\(UUID().uuidString).\(Self.noIndexExtension)", directoryHint: .isDirectory)
            .appending(path: tools.id, directoryHint: .isDirectory)
            .path(percentEncoded: false)
        let started = WorkspaceDatabaseServer(instance: tools.id, folder: RealPath.trimmed(folder), port: port, account: try await account(of: tools))
        let owner = Self.serverStepOwner(key: key, workspace: workspace)

        // A removal can start as soon as the record names this clone, and it must wait for the clone.
        cloningServers.insert(started.folder)
        defer { cloningServers.remove(started.folder) }

        try await timed(Self.recordSaveStep, owner: owner) {
            try await updateRecord(of: workspace, key: key) { record in
                record.servers.append(started)
            }
        }

        // Without a record, nothing would ever remove this clone.
        guard await stateStore.current().worktrees[key]?.workspaces.contains(where: { $0.name == workspace && $0.servers.contains(started) }) == true else {
            return nil
        }

        try await clone(tools, to: started.folder, key: key, workspace: workspace)
        try DatabaseSnapshot.removeFilesOfSource(from: started.folder, kind: tools.kind)

        if tools.kind == .mongodb {
            try await moveReplicaSet(ofClone: started.folder, tools: tools, to: port)
        }

        if tools.kind == .mysql, let worktree = await record(workspace, key: key)?.worktree {
            let stops = setupStopCheck(for: worktree)

            await timed("the read of the table files of \(tools.id)", owner: owner) {
                _ = await TableFiles.readFirstPages(in: started.folder, stops: stops)
            }
        }

        var finished = started

        finished.isComplete = true

        try await timed(Self.recordSaveStep, owner: owner) { [finished] in
            try await updateRecord(of: workspace, key: key) { record in
                record.servers = record.servers.map { $0 == started ? finished : $0 }
            }
        }

        return finished
    }

    static let recordSaveStep = "the save of the record"

    // One clone of an instance at a time (issue #24). The freeze of MySQL and MariaDB changes four
    // settings of the instance and puts the old values back after the clone. A second freeze in that
    // time would read the changed values as the old values, and the instance would keep them.
    private func clone(_ tools: DatabaseTools, to target: String, key: String, workspace: String) async throws {
        let begin = ContinuousClock.now
        let turn = instanceCloneQueues[tools.id, default: SerialQueue()].run {
            try await self.cloneInTurn(tools, to: target, key: key, workspace: workspace, queued: begin)
        }

        try await turn.value
    }

    // A stopped instance writes nothing, and it stays stopped. The queue keeps a start of that
    // instance away from the clone. A removal can come during the wait for the turn. It waits for
    // the setup, so a clone that nobody needs would only make it longer (issue #25).
    private func cloneInTurn(_ tools: DatabaseTools, to target: String, key: String, workspace: String, queued: ContinuousClock.Instant) async throws {
        let owner = Self.serverStepOwner(key: key, workspace: workspace)
        setupStepTimes[owner, default: []].append(SetupStepTime(step: "the wait for another clone of \(tools.id)", began: queued, time: .now - queued))

        guard let worktree = await record(workspace, key: key)?.worktree, !setupStops(in: worktree) else {
            throw CancellationError()
        }

        // A spare is a clone of a running instance. So a stopped instance, which writes nothing,
        // needs none, and its clone below takes no freeze.
        let isRunning = await supervisor.state(of: tools.id)?.isActive == true

        if isRunning, await timed("a spare clone of \(tools.id)", owner: owner, { takeSpareClone(of: tools.id, to: target) }) {
            return
        }

        let source = RealPath.trimmed(catalog.dataFolder(for: tools.runtime).path(percentEncoded: false))

        let isCloned = try await timed("the queue of the services", owner: owner) {
            try await serialWeb {
                guard await self.supervisor.state(of: tools.id)?.isActive != true else {
                    return false
                }

                try await Self.cloneOutsideTheActor(source, to: target)
                return true
            }
        }

        guard !isCloned else {
            return
        }

        guard tools.kind != .mongodb else {
            try await timed("the lock of \(tools.id)", owner: owner) { try await cloneDuringLock(tools, source: source, target: target) }
            return
        }

        let (_, client, work) = try await timed("the client of \(tools.id)", owner: owner) { try await runningClient(tools.id) }
        defer { try? FileManager.default.removeItem(at: work) }

        let freeze = ContinuousClock.now
        let made = try await DatabaseSnapshot(tools: tools, client: client, source: source, target: target) { made in
            await self.nextSpareCloneFolder(of: tools.id, key: key, workspace: workspace, made: made)
        }.take()
        let withSpares = made.isEmpty ? "" : " with \(made.count) spare \(made.count == 1 ? "clone" : "clones")"

        setupStepTimes[owner, default: []].append(SetupStepTime(step: "the freeze of \(tools.id)\(withSpares)", began: freeze, time: .now - freeze))
        activity?.write("workspace", Self.freezeEndText(tools.id, workspace: workspace, spares: made.count))
        keepSpareClones(made, of: tools.id)
    }

    // A sync starts no server during an update or after "Stop all services". So a wait would end
    // with a wrong reason. Nexus itself starts a private server, for the clone of a restore point, so these
    // reasons do not count for it.
    func waitForServer(_ tools: DatabaseTools, port: Int, isPrivate: Bool = false) async throws {
        if !isPrivate {
            try await checkStart(of: tools, port: port)
        }

        let deadline = ContinuousClock.now + ServiceCatalog.workspaceServerStartTimeout
        var accepts = PortInspector.acceptsConnections(port)

        while !accepts, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            accepts = PortInspector.acceptsConnections(port)
        }

        // A second probe right after the first one can fail while the server still handles the
        // first one. So the answer of the wait counts.
        let takesQueries = switch tools.kind {
        case .postgresql: try await takesQueries(tools, port: port, until: deadline)
        case .mongodb: try await becomesPrimary(port: port, until: deadline)
        case .mysql, .mariadb: accepts
        }

        guard takesQueries else {
            throw RuntimeError.unsupported("The database server of \(isPrivate ? "the restore point" : "this workspace") does not start on port \(port). See \(paths.log(tools.id).path(percentEncoded: false)).")
        }
    }

    private func checkStart(of tools: DatabaseTools, port: Int) async throws {
        guard !updatingServices.contains(tools.id) else {
            throw RuntimeError.unsupported(Self.updateText(tools.id))
        }

        guard await !servicesAreStopped() else {
            throw RuntimeError.unsupported(Self.servicesStoppedText)
        }

        // During a hand-over the gate listens on the port, so a probe would end at once (plan item
        // 3e). After the hand-over the probe reaches the server itself.
        if let problem = await serverGate.waitForHandOver(of: port) {
            throw RuntimeError.unsupported(problem)
        }
    }

    func serverClient(_ tools: DatabaseTools, _ server: WorkspaceDatabaseServer) throws -> (DatabaseClient, URL) {
        try preparedClient(tools, endpoint: DatabaseEndpoint(host: "127.0.0.1", port: server.port, account: server.account))
    }

    // The folder with the id of this clone. It exists before the clone has its final name.
    static func cloneFolder(of server: WorkspaceDatabaseServer) -> String {
        (server.folder as NSString).deletingLastPathComponent
    }

    // A clone can hold many files, and each request of nexusd would wait for this removal. A stop of
    // nexusd during the delete leaves a part of the folder. So the folder first gets a new name in
    // one step. No server can start from a folder with that name. A retry of the removal deletes the
    // rest.
    static func removeClone(of server: WorkspaceDatabaseServer) async throws {
        let folder = cloneFolder(of: server)
        let deleting = deletingFolder(of: server)

        try await Task.detached {
            if FileManager.default.fileExists(atPath: folder) {
                try FileManager.default.moveItem(atPath: folder, toPath: deleting)
            }

            try FileManager.default.removeItem(atPath: deleting)
        }.value
    }

    static func hasClone(_ server: WorkspaceDatabaseServer) -> Bool {
        [cloneFolder(of: server), deletingFolder(of: server)].contains(where: FileManager.default.fileExists(atPath:))
    }

    private static let deletingExtension = "deleting"

    // Spotlight skips a folder whose name ends in .noindex, also everything in it. A clone of a data
    // folder gave Spotlight about 145,000 file calls on the Mac of the reporter of issue #25. A file
    // .metadata_never_index in the folder did not keep Spotlight out on macOS 27 (2026-12-22).
    static let noIndexExtension = "noindex"

    private static func deletingFolder(of server: WorkspaceDatabaseServer) -> String {
        "\(cloneFolder(of: server)).\(deletingExtension)"
    }

    // A clone of a setup that a stop of nexusd did not delete, and each spare clone of the earlier
    // run. No record names them. A removal deletes its own clone. So this delete leaves those out.
    // The delete runs outside the actor, because a clone can hold many files.
    func removeClonesOfEarlierRun() async {
        let ofRemovals = Set(await stateStore.current().databaseRemovals.map { URL(filePath: Self.deletingFolder(of: $0.server)).lastPathComponent })
        let folders = (try? FileManager.default.contentsOfDirectory(at: paths.workspaceData, includingPropertiesForKeys: nil)) ?? []
        let leftovers = folders
            .filter { $0.pathExtension == Self.deletingExtension || Self.isSpareCloneFolder($0.lastPathComponent) }
            .filter { !ofRemovals.contains($0.lastPathComponent) }

        Task.detached {
            leftovers.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    // An update runs in the queue, and a sync can wait for that queue. So this stop needs no sync. The
    // sync of that request starts these servers again.
    func stopWorkspaceServers(of instance: String, cause: String) async {
        for (id, process) in runningProcesses where process.log == instance {
            guard let server = process.server else {
                try? await processSupervisor.stop(id, cause: cause)
                runningProcesses[id] = nil
                continue
            }

            await stopServer(id, server, cause: cause)
        }
    }

    static func updateCause(of instance: String) -> String {
        "update of \(instance)"
    }

    // Each complete server of the workspaces and of the removals, with its clone folder on disk and an
    // installed instance. The sync reads this list one time for each run, because databaseRuntimes
    // reads the metadata of each installed runtime from disk. The workspaces come before the removals,
    // so a folder in both lists runs as the server of its workspace. Without includesRunning the list
    // has only the servers of the stopped workspaces, and it reads no runtime when it is empty.
    func workspaceServers(_ state: EngineState, includesRunning: Bool = true) async -> [WorkspaceServerEntry] {
        let ofWorkspaces = state.worktrees.flatMap { key, record in
            record.workspaces.flatMap { workspace in
                workspace.servers.map { (owner: Self.processOwner(key: key, workspace: workspace.name), workspace: workspace.name, server: $0, isStopped: workspace.runState == .stopped) }
            }
        }
        let ofRemovals = state.databaseRemovals.map { (owner: Self.processOwner(key: $0.site, workspace: $0.workspace), workspace: $0.workspace, server: $0.server, isStopped: false) }
        let complete = (ofWorkspaces + ofRemovals).filter { entry in
            (includesRunning || entry.isStopped) && entry.server.isComplete && FileManager.default.fileExists(atPath: entry.server.folder)
        }

        guard !complete.isEmpty else {
            return []
        }

        let runtimes = await databaseRuntimes()

        return complete.compactMap { owner, workspace, server, isStopped in
            guard let tools = runtimes.first(where: { $0.id == server.instance }) else {
                return nil
            }

            let gated = GatedServer(
                folder: server.folder,
                instance: server.instance,
                kind: tools.kind,
                port: server.port,
                socket: paths.workspaceDatabaseSocket(tools.kind, line: tools.runtime.line, port: server.port),
                log: paths.log(server.instance)
            )

            return WorkspaceServerEntry(owner: owner, workspace: workspace, server: server, tools: tools, gated: gated, isStopped: isStopped)
        }
    }

    // The servers that must run now. A removed workspace keeps its server until its dump is complete.
    // A program of an instance that Nexus updates must stop, because the update replaces its files.
    // A stopped workspace runs no server (owner, 2026-11-15). A removal of a stopped workspace runs
    // its server for the dump. Each server that must not run gets the cause of its stop, for the
    // activity log.
    func workspaceServerProcesses(_ servers: [WorkspaceServerEntry]) -> (processes: [BackgroundProcess], stopCauses: [String: String]) {
        var processes: [BackgroundProcess] = []
        var stopCauses: [String: String] = [:]

        for entry in servers {
            let server = entry.server
            let stopCause: String? = if entry.isStopped {
                "the workspace stopped"
            } else if removingServers.contains(server.folder) {
                "removal of the workspace"
            } else if updatingServices.contains(server.instance) {
                Self.updateCause(of: server.instance)
            } else {
                nil
            }

            if let stopCause {
                stopCauses[server.folder] = stopCause
                continue
            }

            if let definition = catalog.workspaceServerDefinition(id: server.folder, instance: server.instance, workspace: entry.workspace, runtime: entry.tools.runtime, port: server.port, folder: URL(filePath: server.folder, directoryHint: .isDirectory), environment: [Self.processMarker: processMarkerValue]) {
                processes.append(BackgroundProcess(owner: entry.owner, command: definition.displayName, log: server.instance, worktree: nil, definition: definition, server: entry.gated))
            }
        }

        return (processes, stopCauses)
    }

    // The configuration can look right while the application still reaches another server, because
    // the names of a workspace and of the main site are the same (D66). A host in config/database.php
    // or code in a service provider can do that. So the application itself answers. The default
    // connection must work. Another connection can name a database that does not exist.
    func checkServers(_ plan: WorkspaceEnvPlan, of written: (site: Site, folder: String, defaultConnection: String?), ownPorts: Set<Int>) async throws -> [String] {
        let wrong = plan.connections.filter { !ownPorts.contains($0.value) }.keys.sorted()

        guard wrong.isEmpty else {
            return wrong.map { "The connection \($0) does not use the database server of this workspace." }
        }

        guard !plan.connections.isEmpty else {
            return []
        }

        let installed = await installer.installedRuntimes()
        let php = try await phpCommand(installedPHP(written.site.php, in: installed))
        let probe = ConfigurationProbe(php: URL(filePath: php.executable), environment: php.environment)
        let reached = try await probe.serverPorts(of: plan.connections.keys.sorted(), root: URL(filePath: written.folder, directoryHint: .isDirectory))

        return plan.connections.keys.sorted().compactMap { name in
            guard let ports = reached[name] else {
                return name == written.defaultConnection ? "The connection \(name) does not reach the database server of this workspace." : nil
            }

            return ports.first { !ownPorts.contains($0) }.map { "The connection \(name) reaches the server on port \($0), and that is not the database server of this workspace." }
        }
    }
}
