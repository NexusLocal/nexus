import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime

// The databases that can have restore points, the save of each day, the export, and the save before a
// command.
extension NexusEngine {
    func publishRestorePoints() {
        guard hasWatchers else {
            return
        }

        Task {
            publish(.restorePoints(await restorePointList(nil)))
        }
    }

    // The databases of a site or of one of its workspaces, with the default connection first. A
    // database on a server that is not of Nexus has no restore points.
    func restorePointPlaces(host: String, workspace: String?) async throws -> [RestorePointPlace] {
        let state = await stateStore.current()

        guard let site = resolvedSites(state).map(\.site).first(where: { $0.hosts.contains(host) }) else {
            throw RuntimeError.unsupported("Nexus has no site \(host).")
        }

        var folder = ProjectFolder.projectFolder(of: site)

        if let workspace {
            folder = try await workspaceOfSite(host: host, name: workspace).workspace.folder
        }

        let files = try await sqliteFiles(of: site, folder: folder)

        let servers = try await databaseConnections(host: host, workspace: workspace).compactMap { connection -> RestorePointPlace? in
            guard let instance = connection.instance, !connection.database.isEmpty else {
                return nil
            }

            let server: DatabaseTarget = workspace.map { .workspace(site: site.host, name: $0, instance: instance) } ?? .instance(instance)
            return RestorePointPlace(target: .server(server, database: connection.database), kind: connection.kind, connection: connection.connection)
        }

        return files.filter(\.isDefault).map(\.place) + servers + files.filter { !$0.isDefault }.map(\.place)
    }

    private struct SQLitePlace {
        let place: RestorePointPlace
        let isDefault: Bool
    }

    private func sqliteFiles(of site: Site, folder: String) async throws -> [SQLitePlace] {
        guard site.kind == .php, PHPProject.type(of: site) == .laravel, let root = LaravelProject.root(containing: URL(filePath: folder, directoryHint: .isDirectory)) else {
            return []
        }

        let rootPath = RealPath.of(root)
        let configuration = try await shownConfiguration(of: site, folder: rootPath)
        let standard = configuration.settings["database.default"]?.value.description

        return SiteDatabases.files(configuration, root: rootPath).map { file in
            let target = RestorePointTarget.file(path: file.path).real
            return SQLitePlace(place: RestorePointPlace(target: target, kind: nil, connection: file.connection), isDefault: file.connection == standard)
        }
    }

    // MARK: Every day

    // Only the databases of the sites, and not the ones of their workspaces. A stopped server does not
    // start for this.
    func saveOfToday(_ settings: RestorePointSettings, now: Date = .now) async {
        guard settings.everyDay else {
            return
        }

        for (site, _) in resolvedSites(await stateStore.current()) {
            for place in (try? await restorePointPlaces(host: site.host, workspace: nil)) ?? [] where !watchingStopped {
                guard await isDue(place.target, now: now) else {
                    continue
                }

                do {
                    _ = try await saveRestorePoint(place.target, name: nil, reason: .daily, site: site.host)
                } catch is PointDatabaseMissing {
                    continue
                } catch {
                    activity?.write("restore point", "Nexus did not save the restore point of today of \(place.target.displayName). \(ErrorText.plain(error))")
                }
            }
        }
    }

    private func isDue(_ target: RestorePointTarget, now: Date) async -> Bool {
        let points = restorePoints.values.filter { $0.target == target }
        let limit = now.addingTimeInterval(-86_400)

        guard !points.contains(where: { $0.reason == .daily && $0.saved > limit }) else {
            return false
        }

        if case .server(let server, _) = target, await supervisor.state(of: server.instanceID)?.isActive != true {
            return false
        }

        guard let newest = points.max(by: { $0.saved < $1.saved }), let content = newest.content, let database = try? await pointDatabase(target) else {
            return true
        }

        defer { database.removeWork() }
        return (try? await database.engine.hasChanged(since: newest.saved, content: content)) ?? true
    }

    // MARK: Export

    // An older file with this name goes away when the new one is complete. The app and the nexus command
    // ask before that.
    func exportDatabase(_ export: DatabaseExport) async throws -> ExportedDatabase {
        guard export.file.hasPrefix("/") else {
            throw RuntimeError.unsupported("Give the full path of the file, for example /Users/you/Downloads/shop.sql.gz.")
        }

        let file = URL(filePath: export.file, directoryHint: .notDirectory)
        let folder = file.deletingLastPathComponent()

        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            throw RuntimeError.unsupported("The folder \(folder.path(percentEncoded: false)) does not exist.")
        }

        guard case .restorePoint(let id) = export.source else {
            guard case .database(let typed) = export.source else {
                throw RuntimeError.unsupported("Nexus does not know what to export.")
            }

            let target = typed.real
            let database = try await pointDatabase(target)
            defer { database.removeWork() }

            let measure = try await database.engine.measure()
            return try await write(export, of: target, kind: database.kind, bytes: measure.bytes, to: file) { [engine = database.engine] progress in
                try await engine.export(to: file, format: export.format, progress: progress)
            }
        }

        let record = try restorePoint(id)

        guard let content = record.content else {
            throw RuntimeError.unsupported(record.failure == nil ? "Nexus still makes the file of this restore point. Export it when it is ready." : "Nexus did not make the file of this restore point, so there is nothing to export.")
        }

        let database = try await storedPointDatabase(record, content: content)
        defer { database.removeWork() }

        return try await write(export, of: record.target, kind: record.kind, bytes: record.databaseBytes ?? record.bytes ?? 0, to: file) { [engine = database.engine, points = restorePointStore.folder(id)] progress in
            try await engine.export(content, in: points, to: file, format: export.format, progress: progress)
        }
    }

    // The file of a restore point needs no server. So the point of a workspace that is gone can still
    // go to a file.
    private func storedPointDatabase(_ record: RestorePointRecord, content: PointContent) async throws -> PointDatabase {
        guard content.database == nil, case .server(let server, let name) = record.target else {
            return try await pointDatabase(record.target)
        }

        guard let tools = await databaseRuntime(server.instanceID) else {
            throw RuntimeError.unsupported("Nexus has no database instance \(server.instanceID). Install it again to export this restore point.")
        }

        return try await pointDatabase(tools: tools, port: tools.kind.standardPort, account: DatabaseAccount(user: "", password: ""), database: name)
    }

    private func write(_ export: DatabaseExport, of target: RestorePointTarget, kind: DatabaseKind?, bytes: Int64, to file: URL, _ work: @escaping @Sendable (TaskProgress) async throws -> PointExport) async throws -> ExportedDatabase {
        guard ExportFormat.formats(of: kind).contains(export.format) else {
            throw RuntimeError.unsupported("\(target.displayName) cannot go to a file of the kind \(export.format.displayName).")
        }

        let compresses = ![.sql, .sqlite].contains(export.format)
        try checkSpace(for: compresses ? bytes / 2 : bytes + bytes / 4, at: file.deletingLastPathComponent(), work: "The export")

        // An update of the server waits for this.
        let reserved = "export \(UUID().uuidString)"
        copyTargets.insert(reserved)
        defer { copyTargets.remove(reserved) }

        let working = startDatabaseWork(on: target.server)
        defer { endDatabaseWork(working) }

        let name = file.lastPathComponent
        let progress = TaskProgress()
        progress.start(total: bytes)

        let result = try await runTask(.exportDatabase(name: target.displayName, target: target, file: name), progress: progress, stopped: { "The export stopped. There is no file \(name)." }, work)

        activity?.write("export", "Nexus wrote \(target.displayName) to \(file.path(percentEncoded: false))")
        return ExportedDatabase(file: file.path(percentEncoded: false), bytes: Self.fileSize(file) ?? 0, notice: result.notice, loadCommand: result.loadCommand)
    }

    // MARK: The save before a command

    // nil when there is nothing to save: the setting is off, the server does not run, the database is
    // empty or not there, or it is not a development database.
    func commandDatabase(_ check: CommandCheck) async throws -> CommandDatabase? {
        let settings = await stateStore.current().restorePointSettings

        guard check.command.effect == .empties ? settings.beforeEmptying : settings.beforeMigrating,
              let target = try await target(of: check),
              let site = await developmentSite(of: target, check: check) else {
            return nil
        }

        if case .server(let server, _) = target, await supervisor.state(of: server.instanceID)?.isActive != true {
            return nil
        }

        let database = try await pointDatabase(target)
        defer { database.removeWork() }

        guard let measure = try await Self.measureIfThere(database.engine), measure.tables > 0 || database.kind == nil && measure.bytes > 0 else {
            return nil
        }

        return CommandDatabase(target: target, bytes: measure.bytes, site: site.host)
    }

    // Only the instances of Nexus count. A workspace has a server of its own, and Nexus saves nothing
    // by itself there (owner, 2026-12-23).
    private func target(of check: CommandCheck) async throws -> RestorePointTarget? {
        let addresses = try await databaseAddresses()

        if let wordPress = check.wordPress {
            let instance = addresses.first { address in
                address.tools.kind.usesMySQLProtocol && Self.reaches(DatabaseAddress(dbHost: wordPress.host), port: address.port, socket: address.socket)
            }

            return instance.map { .server(.instance($0.tools.id), database: wordPress.database) }
        }

        guard let configuration = check.laravel else {
            return nil
        }

        if let file = SiteDatabases.files(configuration, root: check.folder).first {
            return RestorePointTarget.file(path: file.path).real
        }

        let instances = addresses.map { SiteDatabases.Instance(id: $0.tools.id, kind: $0.tools.kind, port: $0.port, socket: $0.socket) }

        return SiteDatabases.list(configuration, instances: instances).first.flatMap { database in
            guard let instance = database.instance, !database.database.isEmpty else {
                return nil
            }

            return .server(.instance(instance), database: database.database)
        }
    }

    private static func reaches(_ address: DatabaseAddress, port: Int, socket: String) -> Bool {
        if case .socket(let path) = address {
            return path == socket
        }

        return address.localPort == port
    }

    // The site that has this database in its own configuration. A test database is in no site. So
    // migrate:fresh --env=testing saves nothing on a test database, and does save when a wrong setting
    // reaches the development database (docs/plan-database-export.md, section 4, choice 7).
    private func developmentSite(of target: RestorePointTarget, check: CommandCheck) async -> Site? {
        let sites = resolvedSites(await stateStore.current()).map(\.site)
        let own = ProjectFolder.locate(URL(filePath: check.folder, directoryHint: .isDirectory), in: sites)?.site

        if let own, await has(own, target) {
            return own
        }

        guard case .server(let server, let name) = target, let address = try? await databaseAddresses().first(where: { $0.tools.id == server.instanceID }) else {
            return nil
        }

        let users = await databaseUsers(kind: address.tools.kind, port: address.port, socket: address.socket)[name] ?? []
        return sites.first { users.contains($0.host) }
    }

    private func has(_ site: Site, _ target: RestorePointTarget) async -> Bool {
        ((try? await restorePointPlaces(host: site.host, workspace: nil)) ?? []).contains { $0.target == target }
    }
}
