import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor

// Restore points (owner, 2026-12-23, docs/plan-database-export.md): a saved state of one database. The
// user, an agent or Nexus itself saves one, and going back first saves the state of now. Each kind
// of database has its own PointEngine. This file keeps the list, the disk space and the order of the
// work.
extension NexusEngine {
    // From this size a save first clones the data folder of the server. A command then waits for the
    // clone and not for the dump.
    static let largeDatabase: Int64 = 1 << 30
    // The servers need some space to write, also when the work itself needs none. A full disk can
    // stop a server so that it does not start again.
    static let spareDiskSpace: Int64 = 1 << 30

    // MARK: The list

    func restorePointList(_ target: RestorePointTarget?) async -> RestorePointList {
        let days = await stateStore.current().restorePointSettings.days
        let records = restorePoints.values.filter { target == nil || $0.target == target }

        return RestorePointList(points: records.sorted { ($0.saved, $0.number) > ($1.saved, $1.number) }.map { info($0, days: days) })
    }

    func info(_ record: RestorePointRecord, days: Int) -> RestorePoint {
        let state: RestorePointState = record.failure.map { .failed(message: $0) } ?? (record.isWriting ? .writing : .ready)

        return RestorePoint(
            id: record.id,
            number: record.number,
            name: record.name,
            target: record.target,
            reason: record.reason,
            site: record.site,
            workspace: record.workspace,
            saved: record.saved,
            keptUntil: record.stays ? nil : record.saved.addingTimeInterval(Double(days) * 86_400),
            bytes: record.bytes,
            state: state,
            notice: record.content?.notice
        )
    }

    func restorePoint(_ id: String) throws -> RestorePointRecord {
        guard let record = restorePoints[id] else {
            throw RuntimeError.unsupported("This restore point does not exist anymore.")
        }

        return record
    }

    private func keep(_ record: RestorePointRecord) throws {
        try restorePointStore.write(record)
        restorePoints[record.id] = record
        publishRestorePoints()
    }

    // MARK: The order of the work

    // Two saves of one database, or a save during the way back, run one after the other. An import or a
    // copy into the same database ends with an error for the second one.
    private func inTurn<Result: Sendable>(_ target: RestorePointTarget, _ work: @escaping @Sendable () async throws -> Result) async throws -> Result {
        let key = Self.key(of: target)
        let turn = restorePointQueues[key, default: SerialQueue()].run(work)

        return try await withTaskCancellationHandler {
            try await turn.value
        } onCancel: {
            turn.cancel()
        }
    }

    static func key(of target: RestorePointTarget) -> String {
        switch target {
        case .server(.instance(let instance), let database): "\(instance) \(database)"
        case .server(.workspace(let site, let name, let instance), let database): "\(site) \(name) \(instance) \(database)"
        case .file(let path): path
        }
    }

    private func reserve(_ target: RestorePointTarget, for work: String) throws -> String? {
        guard case .server(let server, let database) = target else {
            return nil
        }

        let name = if case .workspace(_, let workspace, _) = server {
            Workspace.databaseName(database, workspace: workspace)
        } else {
            database
        }

        return try reserveCopyTarget(name, on: server.instanceID, for: work)
    }

    // MARK: Save

    func saveRestorePoint(_ target: RestorePointTarget, name: String?, reason: RestorePointReason, site: String? = nil) async throws -> SavedRestorePoint {
        try await inTurn(target) {
            let reserved = try await self.reserve(target, for: "save")

            do {
                let saved = try await self.save(target, name: name, reason: reason, site: site)
                await self.release(reserved)
                return saved
            } catch {
                await self.release(reserved)
                throw error
            }
        }
    }

    private func release(_ reserved: String?) {
        if let reserved {
            copyTargets.remove(reserved)
        }
    }

    // The caller has the turn of the database.
    private func save(_ target: RestorePointTarget, name: String?, reason: RestorePointReason, site: String?) async throws -> SavedRestorePoint {
        let begin = ContinuousClock.now
        let database = try await pointDatabase(target)
        defer { database.removeWork() }

        let measure = try await database.engine.measure()
        let id = UUID().uuidString
        let typed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isOfUser = reason == .user

        var record = RestorePointRecord(
            id: id,
            number: nextNumber(of: target),
            name: typed.isEmpty ? reason.standardName : typed,
            target: target,
            kind: database.kind,
            reason: reason,
            site: site,
            workspace: database.workspace,
            saved: .now,
            stays: isOfUser,
            databaseBytes: measure.bytes
        )

        try checkSpace(for: database.needsForSave(measure), at: paths.restorePoints, work: "The restore point")
        _ = try restorePointStore.createFolder(id)

        do {
            if database.savesFromClone(measure) {
                record.clone = try await cloneForSave(database, record: record)
                try keep(record)
                writeFromClone(record)
            } else {
                record = try await writeNow(record, with: database.engine, measure: measure)
                try keep(record)
            }
        } catch {
            restorePoints[id] = nil
            restorePointStore.remove(id)
            throw error
        }

        removeOldRestorePoints(of: target, days: await stateStore.current().restorePointSettings.days)
        activity?.write("restore point", "Nexus saved \"\(record.name)\" of \(target.displayName) in \((ContinuousClock.now - begin).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))")

        return SavedRestorePoint(point: info(record, days: await stateStore.current().restorePointSettings.days), databaseBytes: measure.bytes, seconds: (ContinuousClock.now - begin).inSeconds)
    }

    private func writeNow(_ record: RestorePointRecord, with engine: any PointEngine, measure: DatabaseMeasure) async throws -> RestorePointRecord {
        let folder = restorePointStore.folder(record.id)
        let helper = freeHelperID()
        let database = record.target.displayName
        let progress = TaskProgress()
        progress.start(total: measure.bytes, tables: measure.tables)

        let content = try await runTask(.saveRestorePoint(id: record.id, name: record.name, target: record.target), progress: progress, stopped: { "The save of \(database) stopped. There is no restore point." }) { progress in
            try await engine.save(into: folder, id: helper, progress: progress)
        }

        var finished = record
        finished.content = content
        finished.bytes = content.file == nil ? nil : RestorePointStore.size(of: folder)
        return finished
    }

    // MARK: A large database

    // The clone is one moment of the whole server and takes about a second for each size.
    private func cloneForSave(_ database: PointDatabase, record: RestorePointRecord) async throws -> String {
        guard let tools = database.tools, let source = database.dataFolder else {
            throw RuntimeError.unsupported("Nexus cannot clone this database.")
        }

        let folder = restorePointStore.folder(record.id)
            .appending(path: "clone.\(Self.noIndexExtension)", directoryHint: .isDirectory)
            .appending(path: tools.id, directoryHint: .isDirectory)
        let target = RealPath.trimmed(folder.path(percentEncoded: false))

        if tools.kind == .mongodb {
            guard let address = database.address else {
                throw RuntimeError.unsupported("Nexus cannot clone this database.")
            }

            try await cloneDuringLock(address, instance: database.workspace == nil ? tools : nil, source: source, target: target)
        } else if let client = database.client {
            // A new workspace also clones the instance, and one freeze runs at a time.
            let queue = database.workspace == nil ? tools.id : source
            let turn = instanceCloneQueues[queue, default: SerialQueue()].run {
                _ = try await DatabaseSnapshot(tools: tools, client: client, source: source, target: target).take()
            }

            try await turn.value
        }

        try DatabaseSnapshot.removeFilesOfSource(from: target, kind: tools.kind)
        return target
    }

    // The command that asked for the save goes on during this work.
    func writeFromClone(_ record: RestorePointRecord) {
        let id = record.id

        restorePointWrites[id] = Task {
            do {
                let finished = try await self.dumpClone(record)

                // The user can remove the point during the dump.
                guard self.restorePoints[id] != nil else {
                    return
                }

                try self.keep(finished)
            } catch is CancellationError {
                return
            } catch let stopped as TaskStopped {
                self.failWrite(id, reason: stopped.description)
            } catch {
                self.failWrite(id, reason: ErrorText.plain(error))
            }

            self.restorePointWrites[id] = nil
            self.removeClone(of: id)
        }
    }

    private func failWrite(_ id: String, reason: String) {
        guard var record = restorePoints[id], !watchingStopped else {
            return
        }

        record.failure = reason
        record.clone = nil
        try? keep(record)
        activity?.write("restore point", "Nexus did not make the file of \"\(record.name)\" of \(record.target.displayName). \(reason)")
    }

    private func removeClone(of id: String) {
        let clone = restorePointStore.folder(id).appending(path: "clone.\(Self.noIndexExtension)", directoryHint: .isDirectory)
        let deleting = restorePointStore.root.appending(path: "\(UUID().uuidString).deleting", directoryHint: .isDirectory)

        guard (try? FileManager.default.moveItem(at: clone, to: deleting)) != nil else {
            return
        }

        Task.detached { try? FileManager.default.removeItem(at: deleting) }
    }

    private func dumpClone(_ record: RestorePointRecord) async throws -> RestorePointRecord {
        guard let clone = record.clone, case .server(let server, let name) = record.target, let tools = await databaseRuntime(server.instanceID) else {
            throw RuntimeError.unsupported("The clone of the data is not there anymore.")
        }

        let account = try await pointAccount(server, tools: tools)

        return try await withServer(onClone: clone, tools: tools) { port in
            let database = try await self.pointDatabase(tools: tools, port: port, account: account, database: name)
            defer { database.removeWork() }

            var finished = try await self.writeNow(record, with: database.engine, measure: try await database.engine.measure())
            finished.clone = nil
            return finished
        }
    }

    // A server for a clone, on a free port that no program of the user knows.
    func withServer<Result: Sendable>(onClone folder: String, tools: DatabaseTools, _ work: @Sendable (Int) async throws -> Result) async throws -> Result {
        let port = try IPv4Socket.freeLoopbackPort()

        if tools.kind == .mongodb {
            try await moveReplicaSet(ofClone: folder, tools: tools, to: port)
        }

        if tools.kind == .mysql {
            await TableFiles.readFirstPages(in: folder) { false }
        }

        guard let definition = catalog.workspaceServerDefinition(id: "\(tools.id)-restore-point", instance: tools.id, workspace: "a restore point", runtime: tools.runtime, port: port, folder: URL(filePath: folder, directoryHint: .isDirectory), environment: [Self.processMarker: processMarkerValue]) else {
            throw RuntimeError.unsupported("\(tools.id) has no database server.")
        }

        let server = ProcessSupervisor()
        try await server.start(definition)

        do {
            try await waitForServer(tools, port: port)
            let result = try await work(port)
            try? await server.stop(definition.id, cause: "the end of a restore point")
            return result
        } catch {
            await Task { try? await server.stop(definition.id, cause: "the end of a restore point") }.value
            throw error
        }
    }

    // MARK: Go back

    func goBack(to id: String, origin: RestorePointReason = .goingBack) async throws -> RestoredDatabase {
        let record = try restorePoint(id)

        guard record.failure == nil else {
            throw RuntimeError.unsupported("Nexus did not make the file of this restore point, so you cannot go back to it.")
        }

        guard let content = record.content else {
            throw RuntimeError.unsupported("Nexus still makes the file of this restore point. Go back when it is ready.")
        }

        return try await inTurn(record.target) {
            let reserved = try await self.reserve(record.target, for: "way back")

            do {
                let result = try await self.goBack(to: record, content: content)
                await self.release(reserved)
                return result
            } catch {
                await self.release(reserved)
                throw error
            }
        }
    }

    private func goBack(to record: RestorePointRecord, content: PointContent) async throws -> RestoredDatabase {
        let database = try await pointDatabase(record.target)
        defer { database.removeWork() }

        let name = record.target.displayName
        let measure = try await database.engine.measure()

        try checkSpace(for: database.needsForGoingBack(measure, stored: record.databaseBytes ?? measure.bytes), at: paths.data, work: "Going back")

        let saved = database.engine.keepsOldState ? nil : try await save(record.target, name: nil, reason: .goingBack, site: record.site)
        let begin = ContinuousClock.now
        let helper = freeHelperID()
        let journal = try createJournal(helper)
        let folder = restorePointStore.folder(record.id)
        let progress = TaskProgress()
        progress.start(total: record.databaseBytes, tables: measure.tables)

        defer { finishJournal(helper) }

        do {
            let engine = database.engine
            let result = try await runTask(.goBack(id: record.id, name: record.name, target: record.target), progress: progress, stopped: { "Going back stopped. Nothing changed in \(name)." }) { progress in
                try await engine.goBack(to: content, in: folder, id: helper, journal: journal, progress: progress)
            }

            let seconds = (ContinuousClock.now - begin).inSeconds
            let days = await stateStore.current().restorePointSettings.days
            var shown = record
            shown.content?.notice = result.problem ?? content.notice

            activity?.write("restore point", "\(name) went back to \"\(record.name)\"")

            let undo = try result.undo.map { info(try keepOldState($0, of: record, databaseBytes: measure.bytes), days: days) } ?? saved?.point

            guard let undo else {
                throw RuntimeError.unsupported("\(name) went back, but Nexus did not keep the state before it.")
            }

            removeOldRestorePoints(of: record.target, days: days)
            return RestoredDatabase(point: info(shown, days: days), undo: undo, savingSeconds: saved?.seconds ?? 0, seconds: seconds)
        } catch let damaged as RestorePointDamaged {
            throw RuntimeError.unsupported("\(damaged.description) Nothing changed in \(name).")
        } catch let stopped as TaskStopped {
            throw stopped
        } catch {
            throw RuntimeError.unsupported("Nexus could not load this restore point. Nothing changed in \(name). \(ErrorText.plain(error))")
        }
    }

    // The old database of PostgreSQL is the restore point of the state before the way back.
    @discardableResult
    func keepOldState(_ content: PointContent, of record: RestorePointRecord, databaseBytes: Int64?) throws -> RestorePointRecord {
        let undo = RestorePointRecord(
            id: UUID().uuidString,
            number: nextNumber(of: record.target),
            name: RestorePointReason.goingBack.standardName,
            target: record.target,
            kind: record.kind,
            reason: .goingBack,
            site: record.site,
            workspace: record.workspace,
            saved: .now,
            stays: false,
            content: content,
            databaseBytes: databaseBytes
        )

        _ = try restorePointStore.createFolder(undo.id)
        try keep(undo)
        return undo
    }

    private func nextNumber(of target: RestorePointTarget) -> Int {
        (restorePoints.values.filter { $0.target == target }.map(\.number).max() ?? 0) + 1
    }

    // MARK: Change and remove

    func setStays(_ stays: Bool, restorePoint id: String) throws -> String {
        var record = try restorePoint(id)
        record.stays = stays
        try keep(record)

        return stays ? "\"\(record.name)\" stays until you remove it." : "\"\(record.name)\" goes away after its days."
    }

    func removeRestorePoint(_ id: String) async throws -> String {
        let record = try restorePoint(id)
        try await discard(record)
        return "Nexus removed \"\(record.name)\" of \(record.target.displayName)."
    }

    // A restore point of PostgreSQL is a database on the server. That server must run for its removal.
    private func discard(_ record: RestorePointRecord) async throws {
        if let content = record.content, content.database != nil {
            let database = try await pointDatabase(record.target)
            defer { database.removeWork() }
            try await database.engine.remove(content)
        }

        restorePointWrites.removeValue(forKey: record.id)?.cancel()
        restorePoints[record.id] = nil
        restorePointStore.remove(record.id)
        publishRestorePoints()
    }

    // Only the points that Nexus or an agent made go by themselves. Before a command, the newest 10 of
    // each database stay.
    func removeOldRestorePoints(of target: RestorePointTarget? = nil, days: Int, now: Date = .now) {
        let own = restorePoints.values.filter { !$0.stays && !$0.isWriting && (target == nil || $0.target == target) }
        let limit = now.addingTimeInterval(-Double(days) * 86_400)
        var gone = own.filter { $0.saved < limit }

        for (_, points) in Dictionary(grouping: own, by: { Self.key(of: $0.target) }) {
            let ofCommands = points.filter { if case .command = $0.reason { true } else { false } }
            gone += ofCommands.sorted { $0.number > $1.number }.dropFirst(RestorePointSettings.mostBeforeCommands)
        }

        let ids = Set(gone.map(\.id))

        guard !ids.isEmpty else {
            return
        }

        Task {
            for id in ids {
                if let record = self.restorePoints[id] {
                    try? await self.discard(record)
                }
            }
        }
    }

    // MARK: Settings

    func setRestorePointSettings(_ settings: RestorePointSettings) async throws -> String {
        guard settings.days >= 1 else {
            throw RuntimeError.unsupported("Nexus keeps a restore point for at least 1 day.")
        }

        try await stateStore.update { $0.restorePointSettings = settings }
        removeOldRestorePoints(days: settings.days)
        publishRestorePoints()
        return "The settings of the restore points are changed."
    }

    // MARK: Disk space

    func checkSpace(for bytes: Int64, at folder: URL, work: String) throws {
        let needed = bytes + Self.spareDiskSpace
        let free = freeDiskSpace(folder)

        guard free < needed else {
            return
        }

        throw RuntimeError.unsupported("There is not enough disk space. \(work) needs about \(Self.size(needed)), and \(Self.size(free)) is free.")
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static let volumeSpace: @Sendable (URL) -> Int64 = { folder in
        var place = folder

        while !FileManager.default.fileExists(atPath: place.path(percentEncoded: false)), place.pathComponents.count > 1 {
            place = place.deletingLastPathComponent()
        }

        let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? .max
    }

    // MARK: Start and stop of nexusd

    // A file that a stop of nexusd ended starts again from its clone. A swap that it ended goes on when
    // the server of the database runs.
    func resumeRestorePoints() {
        restorePointStore.removeLeftovers()
        restorePoints = Dictionary(restorePointStore.records().map { ($0.id, $0) }) { first, _ in first }

        for record in restorePoints.values where record.isWriting {
            if let clone = record.clone, FileManager.default.fileExists(atPath: clone) {
                writeFromClone(record)
            } else {
                failWrite(record.id, reason: "nexusd stopped before the file was ready.")
            }
        }
    }

    func stopRestorePointWrites() {
        restorePointWrites.values.forEach { $0.cancel() }
    }

    private func freeHelperID() -> String {
        HelperDatabase.newID()
    }

    private var journals: URL {
        paths.restorePoints.appending(path: ".journals", directoryHint: .isDirectory)
    }

    private func createJournal(_ id: String) throws -> URL {
        let folder = journals.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    // A note that is still there needs the next start of the server.
    private func finishJournal(_ id: String) {
        let folder = journals.appending(path: id, directoryHint: .isDirectory)

        if (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))?.isEmpty == true {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    var openJournals: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: journals, includingPropertiesForKeys: nil)) ?? []
    }
}

extension Duration {
    var inSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
