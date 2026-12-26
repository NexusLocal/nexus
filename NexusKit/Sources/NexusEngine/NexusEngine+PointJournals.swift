import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor

// A save or a way back that uses a helper database on a server. Its folder has this file and the note
// of the engine, and goes away at the end of the work. So a folder without running work belongs to
// work that a stop of nexusd or of the server ended in the middle.
struct PointJournal: Codable, Sendable, Equatable {
    static let file = "journal.json"

    enum Work: String, Codable, Sendable {
        case save
        case goBack = "go_back"
        // An import that replaces only the tables of the file.
        case replaceTables = "replace_tables"
    }

    let work: Work
    // The point that the work saves or goes back to, or the one that Nexus saved before the import.
    let record: RestorePointRecord
    // The size of the data before the way back.
    let databaseBytes: Int64?

    // nil without a note. A note that this version cannot read is an error, because the engine must not
    // guess the step.
    static func note<Note: Decodable>(_ type: Note.Type, at file: URL) throws -> Note? {
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            return nil
        }

        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    }
}

extension NexusEngine {
    private var journals: URL {
        paths.restorePoints.appending(path: ".journals", directoryHint: .isDirectory)
    }

    private func journalFolder(_ id: String) -> URL {
        journals.appending(path: id, directoryHint: .isDirectory)
    }

    func startJournal(_ journal: PointJournal, id: String) throws -> URL {
        let folder = journalFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(journal).write(to: folder.appending(path: PointJournal.file), options: .atomic)
        runningJournals.insert(id)
        return folder
    }

    // isOpen keeps the folder for the next start of the server.
    func endJournal(_ id: String, isOpen: Bool = false) {
        runningJournals.remove(id)

        if !isOpen {
            try? FileManager.default.removeItem(at: journalFolder(id))
        }
    }

    func leaveOpen(_ id: String, of target: RestorePointTarget) {
        endJournal(id, isOpen: true)

        if case .server(let server, _) = target {
            endInterruptedWorkLater(on: server)
        }
    }

    private func openJournals() -> [(id: String, journal: PointJournal)] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: journals.path(percentEncoded: false))) ?? []

        return ids.sorted().filter { !runningJournals.contains($0) }.compactMap { id in
            (try? PointJournal.note(PointJournal.self, at: journalFolder(id).appending(path: PointJournal.file))).map { (id, $0) }
        }
    }

    private func openJournals(of server: DatabaseTarget) -> [(id: String, journal: PointJournal)] {
        openJournals().filter { _, journal in
            if case .server(server, _) = journal.record.target { true } else { false }
        }
    }

    // A server of a workspace starts without a call to nexusd that knows of this work. SQLite ends its
    // own work in the file when a program opens it.
    func endAllInterruptedWork() async {
        for (id, journal) in openJournals() {
            guard case .server(let server, _) = journal.record.target else {
                endJournal(id)
                continue
            }

            if await acceptsConnections(server) {
                await endInterruptedWork(on: server)
            }
        }
    }

    // Runs after each start of a database server, and before new work with a restore point on it.
    // The start of a stopped server calls this itself, inside the queue of the changes. So this must
    // never ask for a start.
    func endInterruptedWork(on server: DatabaseTarget) async {
        guard !openJournals(of: server).isEmpty, await acceptsConnections(server) else {
            return
        }

        let open = openJournals(of: server)

        open.forEach { runningJournals.insert($0.id) }

        let swaps = open.map(\.id).filter { !cleanStarts.contains($0) && hasNote(journalFolder($0)) }

        if !swaps.isEmpty {
            cleanStarts.formUnion(swaps)
            await startCleanly(server)
        }

        for (id, journal) in open {
            let name = journal.record.target.displayName

            do {
                try await endInterrupted(journal, id: id, folder: journalFolder(id))
                endJournal(id)
            } catch {
                endJournal(id, isOpen: true)
                activity?.write("restore point", "Nexus could not end the work in \(name) that a stop ended in the middle. It tries again at the next start of the server. \(ErrorText.plain(error))")
            }
        }
    }

    // The engine writes its note just before the swap.
    private func hasNote(_ folder: URL) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return files.contains { $0 != PointJournal.file }
    }

    private func endInterrupted(_ journal: PointJournal, id: String, folder: URL) async throws {
        let name = journal.record.target.displayName

        // The stop came after the end of the work, and this database is a complete restore point.
        guard !restorePoints.values.contains(where: { $0.content?.database == HelperDatabase.name(.point, id: id) }) else {
            return
        }

        let database = try await connectedPointDatabase(journal.record.target, startsServer: false)
        defer { database.removeWork() }

        let result = try await database.engine.recover(from: folder, id: id)

        if journal.work == .replaceTables {
            let end = result == nil ? "has the data from before it" : "has the tables of the file"
            activity?.write("import", ["The import into \(name) stopped in the middle. \(name) \(end).", result?.problem].compactMap(\.self).joined(separator: " "))
        }

        guard journal.work == .goBack else {
            return
        }

        guard let result else {
            activity?.write("restore point", "The way back of \(name) to \"\(journal.record.name)\" stopped in the middle. \(name) has the data from before it.")
            return
        }

        if let old = result.undo {
            try keepOldState(old, of: journal.record, databaseBytes: journal.databaseBytes)
        }

        activity?.write("restore point", ["\(name) went back to \"\(journal.record.name)\", after a stop in the middle.", result.problem].compactMap(\.self).joined(separator: " "))
    }

    // After a sudden stop during a swap (docs/large-databases-test):
    // - MariaDB 10.11, 11.8 and 12.3 did not start anymore after a second stop during the next swap.
    // - MySQL 8.4 put each file back in its place, and still said that the file of a table with a space
    //   in its name is missing.
    // One normal stop and start before anything else prevents both.
    private func startCleanly(_ server: DatabaseTarget) async {
        guard await databaseRuntime(server.instanceID)?.kind.usesMySQLProtocol == true else {
            return
        }

        let cause = "a clean start after a swap that stopped in the middle"

        guard case .workspace(let site, let name, let instance) = server else {
            guard let definition = try? await serviceDefinition(server.instanceID) else {
                return
            }

            try? await supervisor.stop(definition.id, cause: cause)
            try? await supervisor.start(definition)
            try? await waitForConnections(definition)
            return
        }

        guard let port = try? await workspaceOfSite(host: site, name: name).workspace.servers.first(where: { $0.instance == instance })?.port,
              let (id, process) = runningProcesses.first(where: { $0.value.server?.port == port }),
              let running = process.server else {
            return
        }

        await stopServer(id, running, cause: cause)
        await syncBackgroundProcesses().value
    }

    // The supervisor starts a server again after a sudden stop, and nothing else tells that it runs.
    func endInterruptedWorkLater(on server: DatabaseTarget) {
        Task {
            for _ in 1...60 where !watchingStopped && !openJournals(of: server).isEmpty {
                try? await Task.sleep(for: .seconds(1))

                if await acceptsConnections(server) {
                    await endInterruptedWork(on: server)
                }
            }
        }
    }

    func acceptsConnections(_ server: DatabaseTarget) async -> Bool {
        if case .workspace(let site, let name, let instance) = server {
            let servers = (try? await workspaceOfSite(host: site, name: name))?.workspace.servers ?? []
            return servers.first { $0.instance == instance }.map { PortInspector.acceptsConnections($0.port) } == true
        }

        guard await supervisor.state(of: server.instanceID)?.isActive == true, let port = try? await serviceDefinition(server.instanceID)?.ports.first else {
            return false
        }

        return PortInspector.acceptsConnections(port)
    }
}
