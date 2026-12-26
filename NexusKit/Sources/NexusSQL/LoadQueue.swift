import Foundation

// A table that the file made. The facts come from the server and not from the text of the file.
final class LoadTable {
    let name: String
    var isKnown = false
    // The rows go in the order of the file over one connection at a time.
    var needsOrder = true
    var columns: [String] = []
    var counter: String?
    var hasTrigger = false
    var hasBinaryColumn = false
    // The statements for the indexes and the foreign keys that come after the rows.
    var lateIndexes: [[UInt8]] = []
    var hasLateUnique = false
    var lateForeignKeys: [String] = []

    // Only the queue uses these, under its lock.
    fileprivate var pending = 0
    fileprivate var lane: [LoadQueue.Job] = []
    fileprivate var runsInOrder = false

    init(name: String) {
        self.name = name
    }
}

// Sends statements over some connections at the same time. The reader of the file waits when too
// many bytes wait here. So a large file never sits in memory.
final class LoadQueue: @unchecked Sendable {
    struct Job {
        let table: LoadTable
        let statements: [ClientSession.Statement]
        // The number of SET statements of the file before this job.
        let settings: Int
        let bytes: Int
        let isInOrder: Bool
    }

    private static let mostWaitingBytes = 64_000_000
    private static let attempts = 12
    // A deadlock, a lock that took too long, and a row that changed. The server undid the statement.
    private static let errorsWithRetry = ["ERROR 1213 ", "ERROR 1205 ", "ERROR 1020 "]

    private let lock = NSCondition()
    private let connect: @Sendable () throws(SQLLoadFailure) -> ClientSession
    private var ready: [Job] = []
    private var firstReady = 0
    private var settings: [ClientSession.Statement] = []
    private var waitingBytes = 0
    private var isFinished = false
    private var failure: SQLLoadFailure?
    private var running = 0
    private var sessions: [ObjectIdentifier: ClientSession] = [:]
    private var changed: [String: SQLLoadReport.ChangedRows] = [:]
    private(set) var retries: [String] = []

    init(connections: Int, connect: @escaping @Sendable () throws(SQLLoadFailure) -> ClientSession) {
        self.connect = connect
        running = connections

        for _ in 0..<connections {
            Thread.detachNewThread { [self] in
                work()
            }
        }
    }

    var changedRows: [SQLLoadReport.ChangedRows] {
        lock.withLock { changed.values.sorted { ($0.table, $0.message) < ($1.table, $1.message) } }
    }

    func add(setting: ClientSession.Statement) {
        lock.withLock { settings.append(setting) }
    }

    func send(_ statements: [ClientSession.Statement], to table: LoadTable, inOrder: Bool) throws(SQLLoadFailure) {
        let bytes = statements.reduce(0) { $0 + $1.sql.count }

        lock.lock()
        defer { lock.unlock() }

        while waitingBytes > Self.mostWaitingBytes, failure == nil {
            lock.wait()
        }

        if let failure {
            throw failure
        }

        let job = Job(table: table, statements: statements, settings: settings.count, bytes: bytes, isInOrder: inOrder)
        waitingBytes += bytes
        table.pending += 1

        if inOrder, table.runsInOrder {
            table.lane.append(job)
        } else {
            table.runsInOrder = table.runsInOrder || inOrder
            ready.append(job)
        }

        lock.broadcast()
    }

    func wait(for tables: some Collection<LoadTable>) throws(SQLLoadFailure) {
        lock.lock()
        defer { lock.unlock() }

        while failure == nil, tables.contains(where: { $0.pending > 0 }) {
            lock.wait()
        }

        if let failure {
            throw failure
        }
    }

    func check() throws(SQLLoadFailure) {
        if let failure = lock.withLock({ failure }) {
            throw failure
        }
    }

    func note(_ lines: [String], of table: String) {
        let found = LoadWarning.changes(in: lines)

        guard !found.isEmpty else {
            return
        }

        lock.withLock {
            for message in found {
                let key = "\(table)\n\(LoadWarning.group(message))"
                changed[key, default: .init(table: table, message: message, count: 0)].count += 1
            }
        }
    }

    // Ends the connections. With a reason, the statements that still wait do not run.
    func finish(because reason: SQLLoadFailure? = nil) {
        lock.lock()
        isFinished = true

        if let reason, failure == nil {
            failure = reason
        }

        if failure != nil {
            sessions.values.forEach { $0.stop() }
        }

        lock.broadcast()

        while running > 0 {
            lock.wait()
        }

        lock.unlock()
    }

    private func work() {
        var session: ClientSession?

        while let job = next() {
            do throws(SQLLoadFailure) {
                try run(job, over: &session)
            } catch {
                lock.withLock { failure = failure ?? error }
            }

            done(job)
        }

        session?.close()

        lock.withLock {
            running -= 1
            lock.broadcast()
        }
    }

    private func next() -> Job? {
        lock.lock()
        defer { lock.unlock() }

        while firstReady == ready.count, !isFinished, failure == nil {
            lock.wait()
        }

        guard failure == nil, firstReady < ready.count else {
            return nil
        }

        let job = ready[firstReady]
        firstReady += 1

        if firstReady > 1000 {
            ready.removeFirst(firstReady)
            firstReady = 0
        }

        return job
    }

    private func done(_ job: Job) {
        lock.withLock {
            waitingBytes -= job.bytes
            job.table.pending -= 1

            if job.isInOrder, job.table.lane.isEmpty {
                job.table.runsInOrder = false
            } else if job.isInOrder {
                ready.append(job.table.lane.removeFirst())
            }

            lock.broadcast()
        }
    }

    private func run(_ job: Job, over session: inout ClientSession?) throws(SQLLoadFailure) {
        for attempt in 1...Self.attempts {
            do throws(SQLLoadFailure) {
                let current: ClientSession

                if let session {
                    current = session
                } else {
                    current = try open()
                    session = current
                }

                try applySettings(upTo: job.settings, to: current)

                for statement in job.statements {
                    note(try current.run([statement]), of: job.table.name)
                }

                return
            } catch {
                // The client stops at an error. So the next statement needs a new connection.
                forget(session)
                session = nil

                // A second part of a job is an index, and the server does not undo the parts before it.
                guard attempt < Self.attempts, job.statements.count == 1, Self.errorsWithRetry.contains(where: error.text.contains) else {
                    throw error
                }

                lock.withLock { retries.append("\(job.table.name): \(error.text)") }

                // Two statements that undo each other again and again get another order this way.
                Thread.sleep(forTimeInterval: Double.random(in: 0...0.05) * Double(attempt))
            }
        }
    }

    private func open() throws(SQLLoadFailure) -> ClientSession {
        let session = try connect()

        lock.withLock {
            sessions[ObjectIdentifier(session)] = session

            if failure != nil {
                session.stop()
            }
        }

        return session
    }

    private func forget(_ session: ClientSession?) {
        guard let session else {
            return
        }

        lock.withLock { sessions[ObjectIdentifier(session)] = nil }
    }

    // The client writes its warnings before Nexus reads them. So many statements at once could fill
    // the pipe, and both sides would wait.
    private func applySettings(upTo count: Int, to session: ClientSession) throws(SQLLoadFailure) {
        while session.appliedSettings < count {
            let from = session.appliedSettings
            let part = lock.withLock { Array(settings[from..<min(count, from + 100)]) }

            try session.run(part)
            session.appliedSettings = from + part.count
        }
    }
}

// The warnings of the server that tell that it changed a row.
enum LoadWarning {
    // A duplicate name of an index, an old notation, and other warnings about definitions.
    private static let harmless: Set<String> = [
        "1062", "1300", "1906", "6414", "1681", "1287", "3719", "3778", "4166", "1051", "1831", "3135", "3090", "6117", "1618", "124", "139",
    ]

    // A line of the client is "Warning (Code 1265): Data truncated for column 'name' at row 3".
    static func changes(in lines: [String]) -> [String] {
        lines.compactMap { line in
            guard line.hasPrefix("Warning (Code ") || line.hasPrefix("Error (Code "), let open = line.range(of: "(Code "), let close = line.range(of: "): ", range: open.upperBound..<line.endIndex) else {
                return nil
            }

            return harmless.contains(String(line[open.upperBound..<close.lowerBound])) ? nil : String(line[close.upperBound...])
        }
    }

    // The same message for another row.
    static func group(_ message: String) -> String {
        message.range(of: " at row ").map { String(message[..<$0.lowerBound]) } ?? message
    }
}
