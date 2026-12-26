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
        let wanted = target?.real
        let records = restorePoints.values.filter { wanted == nil || $0.target == wanted }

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
            keptUntil: record.end(days: days),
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

    func saveRestorePoint(_ typed: RestorePointTarget, name: String?, reason: RestorePointReason, site: String? = nil) async throws -> SavedRestorePoint {
        let target = typed.real

        return try await inTurn(target) {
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

    // An import or a copy that replaces data has the reservation of the database already. It changes
    // nothing when this save fails.
    func saveBeforeReplacing(_ database: String, on server: DatabaseTarget, with source: String) async throws -> String {
        _ = try await pointBeforeReplacing(database, on: server, with: source)
        return Self.savedText(database)
    }

    func pointBeforeReplacing(_ database: String, on server: DatabaseTarget, with source: String) async throws -> RestorePointRecord {
        let target = RestorePointTarget.server(server, database: database)
        let saved = try await inTurn(target) { try await self.save(target, name: nil, reason: .dumpImport(file: source), site: nil) }

        return try restorePoint(saved.point.id)
    }

    static func savedText(_ database: String) -> String {
        " Nexus saved a restore point of the old \(database) first."
    }

    private func release(_ reserved: String?) {
        if let reserved {
            copyTargets.remove(reserved)
        }
    }

    // The caller has the turn of the database.
    private func save(_ target: RestorePointTarget, name: String?, reason: RestorePointReason, site: String?) async throws -> SavedRestorePoint {
        let begin = ContinuousClock.now
        let work = startDatabaseWork(on: target.server)
        defer { endDatabaseWork(work) }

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
                record = try await writeWithJournal(record, with: database.engine, measure: measure)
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

    // PostgreSQL makes a helper database. After a stop in the middle, the journal tells that this one is
    // not complete.
    private func writeWithJournal(_ record: RestorePointRecord, with engine: any PointEngine, measure: DatabaseMeasure) async throws -> RestorePointRecord {
        let helper = HelperDatabase.newID()
        let journal = try startJournal(PointJournal(work: .save, record: record, databaseBytes: nil), id: helper)

        do {
            let finished = try await writeNow(record, with: engine, measure: measure, helper: helper)
            try keep(finished)
            endJournal(helper)
            return finished
        } catch {
            if case .failure = await Task(operation: { try await engine.recover(from: journal, id: helper) }).result {
                endJournal(helper, isOpen: true)
            } else {
                endJournal(helper)
            }

            throw error
        }
    }

    private func writeNow(_ record: RestorePointRecord, with engine: any PointEngine, measure: DatabaseMeasure, helper: String = HelperDatabase.newID()) async throws -> RestorePointRecord {
        let folder = restorePointStore.folder(record.id)
        let database = record.target.displayName
        let progress = TaskProgress()
        progress.start(total: measure.bytes, tables: measure.tables)

        let content = try await runTask(.saveRestorePoint(id: record.id, name: record.name, target: record.target), id: record.id, progress: progress, stopped: { "The save of \(database) stopped. There is no restore point." }) { progress in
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

    // The command that asked for the save goes on during this work, for example migrate:fresh. So the
    // clone can be the only place with the old data, and it stays after an error. checkRestorePoints
    // then tries again. Two servers cannot run on one clone.
    func writeFromClone(_ point: RestorePointRecord) {
        let id = point.id

        guard restorePointWrites[id] == nil else {
            return
        }

        var record = point

        if record.failure != nil {
            record.failure = nil
            try? keep(record)
        }

        restorePointWrites[id] = Task { [record] in
            do {
                let finished = try await self.dumpClone(record)

                // The user can remove the point during the dump.
                guard self.restorePoints[id] != nil else {
                    return
                }

                try self.keep(finished)
            } catch is CancellationError {
                return
            } catch let stopped as TaskStopped where record.reason == .user {
                self.failWrite(id, reason: stopped.description, keepsClone: false)
            } catch is TaskStopped {
                self.failWrite(id, reason: "You stopped it.", keepsClone: true)
            } catch {
                self.failWrite(id, reason: ErrorText.plain(error), keepsClone: true)
            }

            // nexusd stops, and its next start makes the file from the clone again.
            if self.restorePoints[id]?.isWriting == true {
                return
            }

            self.restorePointWrites[id] = nil

            if self.restorePoints[id]?.clone == nil {
                self.removeClone(of: id)
            }
        }
    }

    private func failWrite(_ id: String, reason: String, keepsClone: Bool) {
        guard var record = restorePoints[id], !watchingStopped else {
            return
        }

        record.failure = keepsClone ? "\(reason) \(RestorePointText.triesAgain)" : reason
        record.clone = keepsClone ? record.clone : nil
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
        guard let clone = record.clone, case .server(let server, let name) = record.target else {
            throw RuntimeError.unsupported("This restore point has no clone.")
        }

        guard let tools = await databaseRuntime(server.instanceID) else {
            throw RuntimeError.unsupported("Nexus has no database instance \(server.instanceID). Install it again.")
        }

        let account = try await pointAccount(server, tools: tools)

        return try await withServer(onClone: clone, tools: tools) { port in
            let database = try await self.pointDatabase(tools: tools, port: port, account: account, database: name)
            defer { database.removeWork() }

            // The disk can be fuller than at the save, for example at a new try some days later.
            let measure = try await database.engine.measure()
            try await self.checkSpace(for: database.needsForSave(measure), at: self.paths.restorePoints, work: "The restore point")

            var finished = try await self.writeNow(record, with: database.engine, measure: measure)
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

        defer {
            if let temporaryFolder = definition.environment["TMPDIR"] {
                try? FileManager.default.removeItem(atPath: temporaryFolder)
            }
        }

        let server = ProcessSupervisor()
        try await server.start(definition)

        do {
            try await waitForQueries(tools, port: port, owner: "the restore point")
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

        if let failure = record.failure {
            throw RuntimeError.unsupported("Nexus did not make the file of this restore point, so you cannot go back to it. \(failure)")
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
        let work = startDatabaseWork(on: record.target.server)
        defer { endDatabaseWork(work) }

        let database = try await pointDatabase(record.target)
        defer { database.removeWork() }

        let name = record.target.displayName
        let existing = try await Self.measureIfThere(database.engine)
        let measure = existing ?? DatabaseMeasure(bytes: 0, diskBytes: 0, tables: 0)

        try checkSpace(for: database.needsForGoingBack(measure, stored: record.databaseBytes ?? measure.bytes), at: paths.data, work: "Going back")

        if existing == nil {
            try await database.engine.createEmpty()
        }

        let saved = existing == nil || database.engine.keepsOldState ? nil : try await save(record.target, name: nil, reason: .goingBack, site: record.site)
        let begin = ContinuousClock.now
        let helper = HelperDatabase.newID()
        let journal = try startJournal(PointJournal(work: .goBack, record: record, databaseBytes: measure.bytes), id: helper)
        let progress = TaskProgress()
        progress.start(total: record.databaseBytes, tables: measure.tables)

        let result = try await load(record, content: content, with: database.engine, helper: helper, journal: journal, progress: progress)
        let seconds = (ContinuousClock.now - begin).inSeconds
        let days = await stateStore.current().restorePointSettings.days
        var shown = record
        shown.content?.notice = result.problem ?? content.notice

        activity?.write("restore point", "\(name) went back to \"\(record.name)\"")

        var undo = saved?.point

        if let old = result.undo, existing != nil {
            undo = info(try keepOldState(old, of: record, databaseBytes: measure.bytes), days: days)
        } else if let old = result.undo {
            try? await database.engine.remove(old)
        }

        endJournal(helper)
        removeOldRestorePoints(of: record.target, days: days)
        return RestoredDatabase(point: info(shown, days: days), undo: undo, savingSeconds: saved?.seconds ?? 0, seconds: seconds)
    }

    private func load(_ record: RestorePointRecord, content: PointContent, with engine: any PointEngine, helper: String, journal: URL, progress: TaskProgress) async throws -> PointReturn {
        let name = record.target.displayName
        let folder = restorePointStore.folder(record.id)

        do {
            return try await runTask(.goBack(id: record.id, name: record.name, target: record.target), progress: progress, stopped: { "Going back stopped. Nothing changed in \(name)." }) { progress in
                try await engine.goBackOrRecover(to: content, in: folder, id: helper, journal: journal, progress: progress)
            }
        } catch let interrupted as SwapInterrupted {
            leaveOpen(helper, of: record.target)
            throw interrupted
        } catch {
            endJournal(helper)

            switch error {
            case let damaged as RestorePointDamaged:
                throw RuntimeError.unsupported("\(damaged.description) Nothing changed in \(name).")
            case let stopped as TaskStopped:
                throw stopped
            default:
                throw RuntimeError.unsupported("Nexus could not load this restore point. Nothing changed in \(name). \(ErrorText.plain(error))")
            }
        }
    }

    // nil when the database is gone, for example after wp db drop. There is no state of now then.
    static func measureIfThere(_ engine: any PointEngine) async throws -> DatabaseMeasure? {
        do {
            return try await engine.measure()
        } catch is PointDatabaseMissing {
            return nil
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

    // A way back to this point ends first.
    private func discard(_ record: RestorePointRecord) async throws {
        try await inTurn(record.target) { try await self.discardNow(record) }
    }

    // A restore point of PostgreSQL is a database on the server. That server must run for its removal.
    private func discardNow(_ record: RestorePointRecord) async throws {
        if let content = record.content, content.database != nil, await hasServer(of: record.target) {
            let database = try await pointDatabase(record.target)
            defer { database.removeWork() }
            try await database.engine.remove(content)
        }

        restorePointWrites.removeValue(forKey: record.id)?.cancel()
        _ = stopTask(record.id)
        restorePoints[record.id] = nil
        restorePointStore.remove(record.id)
        publishRestorePoints()
    }

    // Without its server, for example after the removal of a workspace, the database of the point is
    // gone too.
    private func hasServer(of target: RestorePointTarget) async -> Bool {
        guard case .server(let server, _) = target, await databaseRuntime(server.instanceID) != nil else {
            return false
        }

        guard case .workspace(let site, let name, let instance) = server else {
            return true
        }

        return (try? await workspaceOfSite(host: site, name: name))?.workspace.servers.contains { $0.instance == instance } == true
    }

    // Only the points that Nexus or an agent made go by themselves. Before a command, the newest 10 of
    // each database stay.
    func removeOldRestorePoints(of target: RestorePointTarget? = nil, days: Int, now: Date = .now) {
        let own = restorePoints.values.filter { !$0.stays && !$0.isWriting && (target == nil || $0.target == target) }
        var gone = own.filter { record in record.end(days: days).map { $0 < now } == true }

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
                if let record = self.restorePoints[id], await !self.needsStoppedServer(record) {
                    try? await self.discard(record)
                }
            }
        }
    }

    // The removal of a database of PostgreSQL would start a server that the user stopped. The point goes
    // after the next start of that server.
    private func needsStoppedServer(_ record: RestorePointRecord) async -> Bool {
        guard record.content?.database != nil, case .server(let server, _) = record.target, await hasServer(of: record.target) else {
            return false
        }

        return await !acceptsConnections(server)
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

        throw RuntimeError.unsupported("\(RestorePointText.notEnoughSpace) \(work) needs about \(Self.size(needed)), and \(Self.size(free)) is free.")
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static let volumeSpace: @Sendable (URL) -> Int64 = { folder in
        var place = folder

        while !FileManager.default.fileExists(atPath: place.path(percentEncoded: false)), place.pathComponents.count > 1 {
            place = place.deletingLastPathComponent()
        }

        let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])

        // macOS gives 0 here for a disk that is not APFS or HFS+, for example a USB stick with exFAT.
        if let space = values?.volumeAvailableCapacityForImportantUsage, space > 0 {
            return space
        }

        return values?.volumeAvailableCapacity.map(Int64.init) ?? .max
    }

    // MARK: Start and stop of nexusd

    func readRestorePoints() {
        restorePointStore.removeLeftovers()
        restorePoints = Dictionary(restorePointStore.records().map { ($0.id, $0) }) { first, _ in first }
        publishRestorePoints()
    }

    // A file that a stop of nexusd or an error ended starts again from its clone. A failed point that is
    // past its days goes away now, so it gets no new try.
    func resumeRestorePointWrites(days: Int, now: Date = .now) {
        for record in restorePoints.values where record.failure == nil || record.end(days: days).map({ $0 < now }) != true {
            guard record.content == nil, let clone = record.clone else {
                removeClone(of: record.id)
                continue
            }

            if FileManager.default.fileExists(atPath: clone) {
                writeFromClone(record)
            } else {
                failWrite(record.id, reason: "The clone of the data is not there anymore.", keepsClone: false)
            }
        }
    }

    // The clones stay for the next start of nexusd.
    func stopRestorePointWrites() async {
        restorePointCheck?.cancel()

        for (id, write) in restorePointWrites {
            write.cancel()
            _ = stopTask(id)
        }

        for write in restorePointWrites.values {
            await write.value
        }
    }

    // Each hour: the points that go away by themselves, and the save of each day.
    func startRestorePointChecks() {
        guard restorePointCheck == nil else {
            return
        }

        restorePointCheck = Task { [weak self, wait = restorePointCheckWait] in
            repeat {
                await self?.checkRestorePoints()
            } while (try? await Task.sleep(for: wait)) != nil && self != nil
        }
    }

    // The restore points of a workspace go some days after it. A database inside a server of
    // PostgreSQL is gone with that server. A site that is not in Nexus now can come back, so its
    // points stay as they are.
    func updatePointsOfGoneWorkspaces() async {
        let state = await stateStore.current()
        let sites = resolvedSites(state).map(\.site)

        for record in restorePoints.values where record.workspaceGone == nil && !record.isWriting {
            guard case .server(.workspace(let host, let name, _), _) = record.target,
                  let site = sites.first(where: { $0.hosts.contains(host) }),
                  let worktrees = state.worktrees[ProjectFolder.workspaceKey(of: site)],
                  !worktrees.workspaces.contains(where: { $0.name == name }) else {
                continue
            }

            guard record.content?.database == nil else {
                try? await discard(record)
                continue
            }

            var changed = record
            changed.workspaceGone = .now
            changed.stays = false
            try? keep(changed)
        }
    }

    private func checkRestorePoints() async {
        let settings = await stateStore.current().restorePointSettings
        await endAllInterruptedWork()
        await updatePointsOfGoneWorkspaces()
        removeOldRestorePoints(days: settings.days)
        resumeRestorePointWrites(days: settings.days)
        await saveOfToday(settings)
    }

}

extension Duration {
    var inSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
