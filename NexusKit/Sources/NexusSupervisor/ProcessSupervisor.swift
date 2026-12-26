import Darwin
import Foundation
import NexusCore

public enum SupervisorError: Error, Equatable, CustomStringConvertible {
    case portInUse(port: Int, owner: PortOwner?)
    case unknownService(String)
    case launchFailed(String)

    public var description: String {
        switch self {
        case .portInUse(let port, let owner?):
            "Port \(port) is in use by \(owner.description). Stop that app, or give the service another port."
        case .portInUse(let port, nil):
            "Port \(port) is in use by a process that Nexus cannot see, probably one of another user. Stop it, or give the service another port."
        case .unknownService(let id):
            "Nexus has no service \(id)."
        case .launchFailed(let reason):
            "The service did not start: \(reason)"
        }
    }
}

public struct RestartPolicy: Sendable {
    public var firstDelay: Duration
    public var maximumDelay: Duration
    public var stableAfter: Duration
    public var maximumQuickRestarts: Int
    public var stopTimeout: Duration

    public static let standard = RestartPolicy(
        firstDelay: .seconds(1),
        maximumDelay: .seconds(60),
        stableAfter: .seconds(60),
        maximumQuickRestarts: 5,
        stopTimeout: .seconds(10)
    )

    public init(firstDelay: Duration, maximumDelay: Duration, stableAfter: Duration, maximumQuickRestarts: Int, stopTimeout: Duration) {
        self.firstDelay = firstDelay
        self.maximumDelay = maximumDelay
        self.stableAfter = stableAfter
        self.maximumQuickRestarts = maximumQuickRestarts
        self.stopTimeout = stopTimeout
    }

    func delay(forAttempt attempt: Int) -> Duration {
        let factor = 1 << min(attempt - 1, 16)
        return min(firstDelay * factor, maximumDelay)
    }
}

// Starts each service as a child process, writes its output to its log file, and starts it again
// after an unexpected exit. A service that exits quickly again and again is marked as failed, so
// a broken configuration does not restart forever.
public actor ProcessSupervisor {
    private struct Managed {
        var definition: ServiceDefinition
        var state: ServiceState
        var process: Process?
        // The last program. A stop can wait for its group after its main process ended.
        var latestProcess: Process?
        var startedAt: Date?
        var quickRestarts = 0
        var stopping = false
        // A stop can wait for the end of its program. The report waits for the stopped state. So
        // the line comes at the end of the stop.
        var stopReport: (cause: String, pid: Int32?)?

        // Only a stop of a program that runs or waits for its restart gets a report.
        mutating func beginStop(cause: String) {
            if state.isActive {
                stopReport = (cause, state.pid)
            }

            stopping = true
        }
    }

    private let policy: RestartPolicy
    private var closed = false
    private var changeHandler: (@Sendable () -> Void)?
    private var reportHandler: (@Sendable (SupervisorReport) -> Void)?
    private var services: [String: Managed] = [:] {
        didSet { changeHandler?() }
    }

    public init(policy: RestartPolicy = .standard) {
        self.policy = policy
    }

    // The handler runs after each change of a service, also after an exit that nobody asked for.
    public func onChange(_ handler: @escaping @Sendable () -> Void) {
        changeHandler = handler
    }

    // The handler runs inside the supervisor. So a stop of nexusd loses no report.
    public func onReport(_ handler: @escaping @Sendable (SupervisorReport) -> Void) {
        reportHandler = handler
    }

    private func report(_ id: String, pid: Int32?, _ event: SupervisorReport.Event) {
        guard let managed = services[id] else {
            return
        }

        reportHandler?(SupervisorReport(id: id, name: managed.definition.activityName, pid: pid, ports: managed.definition.ports, event: event))
    }

    // The gate of a stopped workspace server holds a handed-over port with its listener on all
    // addresses. So that port is not free, and the server binds it anyway (plan item 3e). A
    // workspace server has one port, so handedOver covers each port of the definition.
    public func start(_ definition: ServiceDefinition, handedOver: Bool = false) async throws {
        guard !closed else {
            return
        }

        if let current = services[definition.id], current.state.isActive {
            return
        }

        for port in definition.ports where !handedOver {
            guard await PortInspector.becomesFree(port) else {
                throw SupervisorError.portInUse(port: port, owner: PortInspector.owner(of: port))
            }
        }

        // Another start of the same service can run during the wait for the ports.
        if let current = services[definition.id], current.state.isActive {
            return
        }

        guard !closed else {
            return
        }

        services[definition.id] = Managed(definition: definition, state: .stopped)
        try launch(definition.id)
    }

    public func stop(_ id: String, cause: String) async throws {
        guard var managed = services[id] else {
            throw SupervisorError.unknownService(id)
        }

        managed.beginStop(cause: cause)
        services[id] = managed

        guard let process = managed.process, process.isRunning else {
            if let ended = managed.process {
                endProcessGroup(of: ended)
            }
            markStopped(id)
            return
        }

        let definition = managed.definition
        let stopTimeout = definition.stopTimeout ?? policy.stopTimeout
        let deadline = ContinuousClock.now + stopTimeout

        if let socket = definition.greetingSocket, let startedAt = managed.startedAt {
            let startEnds = startedAt.addingTimeInterval(definition.startTimeout.timeInterval)
            let waitEnds = Date.now.addingTimeInterval(min(Self.greetingWait, stopTimeout / 2).timeInterval)

            await waitForGreeting(on: socket, of: process, until: min(startEnds, waitEnds))
        }

        // The program can end during the wait for its greeting. Its number can then belong to
        // another process.
        if definition.stopsGroup {
            ProcessGroup.signal(process, definition.stopSignal)
        } else if process.isRunning {
            kill(process.processIdentifier, definition.stopSignal)
        }

        while definition.stopsGroup ? ProcessGroup.hasPrograms(process) : process.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }

        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }

        endProcessGroup(of: process)
        markStopped(id)
    }

    // MariaDB 11.8 ignores SIGTERM between the bind of its socket and its first greeting. A stop in
    // that time waits for the stop timeout and ends with SIGKILL. So a stop during the start of such
    // a server first waits for its greeting (owner, 2026-11-15). That wait is part of the stop
    // timeout, so a stop of nexusd stays within the ExitTimeOut of launchd. A normal start greets
    // within one second, so the wait has a short limit (owner, 2026-11-15).
    static let greetingWait: Duration = .seconds(5)

    private func waitForGreeting(on socket: URL, of process: Process, until deadline: Date) async {
        let path = socket.path(percentEncoded: false)

        while process.isRunning, Date.now < deadline {
            if await ServerReadiness.receivesGreeting(socket: path, timeout: 0.5) {
                return
            }

            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // Ends a service at once, without its stop signal and without a restart.
    public func end(_ id: String, cause: String) {
        guard var managed = services[id] else {
            return
        }

        managed.beginStop(cause: cause)
        services[id] = managed

        if let process = managed.latestProcess {
            endProcessGroup(of: process)
        }

        markStopped(id)
    }

    // Workers that stay after the main process ended, for example the workers of a php-fpm that got
    // SIGKILL, keep the port or the socket of the service. Then each new start fails.
    private func endProcessGroup(of process: Process) {
        ProcessGroup.signal(process, SIGKILL)
    }

    // The services stop at the same time, so a database that writes its data to disk does not
    // make the others wait. A service without a port goes first. A worker then ends its job while
    // the database server of its workspace still runs.
    public func stopAll(cause: String) async {
        await stopPrograms(cause: cause)
        await stopServers(cause: cause)
    }

    // Several supervisors stop at the same time, in the two steps of stopAll. A worker of one
    // supervisor can use a database of another one. So each step waits for that step in all the
    // supervisors. The whole stop then takes one stop timeout of a program and one of a server at
    // most, and a stop of nexusd stays within the ExitTimeOut of launchd (owner, 2026-11-16).
    public static func stopAll(of supervisors: [ProcessSupervisor], cause: String) async {
        await withTaskGroup { group in
            for supervisor in supervisors {
                group.addTask { await supervisor.stopPrograms(cause: cause) }
            }
        }

        await withTaskGroup { group in
            for supervisor in supervisors {
                group.addTask { await supervisor.stopServers(cause: cause) }
            }
        }
    }

    private func stopPrograms(cause: String) async {
        await stopAtTheSameTime(services.filter { $0.value.definition.ports.isEmpty }.map(\.key), cause: cause)
    }

    private func stopServers(cause: String) async {
        await stopAtTheSameTime(services.filter { !$0.value.definition.ports.isEmpty }.map(\.key), cause: cause)
    }

    private func stopAtTheSameTime(_ ids: [String], cause: String) async {
        await withTaskGroup { group in
            for id in ids {
                group.addTask { try? await self.stop(id, cause: cause) }
            }
        }
    }

    // A start can wait for its turn on this actor. After this call that start does nothing, so no
    // program stays after a stop of nexusd.
    public func closeForGood() {
        closed = true
    }

    public func stopForGood(cause: String) async {
        closeForGood()
        await stopAll(cause: cause)
    }

    public func status() -> [ServiceStatus] {
        services.values
            .map { ServiceStatus(id: $0.definition.id, displayName: $0.definition.displayName, ports: $0.definition.ports, state: $0.state) }
            .sorted { $0.id < $1.id }
    }

    public func state(of id: String) -> ServiceState? {
        services[id]?.state
    }

    // The process of a running service. For nginx it is the master process.
    public func processIdentifier(of id: String) -> pid_t? {
        guard let process = services[id]?.process, process.isRunning else {
            return nil
        }

        return process.processIdentifier
    }

    // Sends a signal to a running service, for example SIGHUP to make nginx read its
    // configuration again. Returns false when the service does not run.
    @discardableResult
    public func signal(_ id: String, _ signal: Int32) -> Bool {
        guard let process = services[id]?.process, process.isRunning else {
            return false
        }

        return kill(process.processIdentifier, signal) == 0
    }

    // Sends a reload signal and keeps the definition of the new configuration. The process stays.
    // Its ports can change, for example after a graceful restart of Apache. The status then shows
    // the new ports. A service that waits for a restart gets the new definition at that restart.
    // Returns false when the service does not run.
    @discardableResult
    public func reload(_ definition: ServiceDefinition, signal: Int32) -> Bool {
        guard var managed = services[definition.id] else {
            return false
        }

        if managed.definition != definition {
            managed.definition = definition
            services[definition.id] = managed
        }

        guard let process = managed.process, process.isRunning else {
            return false
        }

        return kill(process.processIdentifier, signal) == 0
    }

    private func launch(_ id: String) throws {
        guard var managed = services[id] else {
            throw SupervisorError.unknownService(id)
        }

        let definition = managed.definition
        let log = try LogFile.openForAppending(definition.logFile)

        if let temporaryFolder = definition.environment["TMPDIR"] {
            try FileManager.default.createDirectory(atPath: temporaryFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let process = Process()
        process.executableURL = definition.executable
        process.arguments = definition.arguments
        process.environment = ChildEnvironment.base().merging(definition.environment) { _, service in service }
        process.currentDirectoryURL = definition.workingDirectory
        process.standardOutput = log
        process.standardError = log
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            let end = ProcessEnd(reason: finished.terminationReason, status: finished.terminationStatus)
            Task { await self?.handleExit(of: id, pid: finished.processIdentifier, end: end) }
        }

        do {
            try ProcessLaunch.run(process)
        } catch {
            managed.state = .failed(reason: error.localizedDescription)
            services[id] = managed
            report(id, pid: nil, .notStarted(reason: error.localizedDescription))
            throw SupervisorError.launchFailed(error.localizedDescription)
        }

        managed.process = process
        managed.latestProcess = process
        managed.startedAt = .now
        managed.stopping = false
        managed.state = .running(pid: process.processIdentifier, since: .now)
        services[id] = managed
        report(id, pid: process.processIdentifier, .started)
    }

    private func handleExit(of id: String, pid: Int32, end: ProcessEnd) async {
        guard var managed = services[id], let process = managed.process, process.processIdentifier == pid else {
            return
        }

        managed.process = nil

        // A stop of a group waits for the programs that still end their work.
        if !managed.stopping || !managed.definition.stopsGroup {
            endProcessGroup(of: process)
        }

        if managed.stopping {
            setStopped(&managed, id)
            return
        }

        guard managed.definition.restartsAfterExit else {
            managed.state = .failed(reason: end.lastEndText)
            services[id] = managed
            report(id, pid: pid, .ended(end, restartAttempt: nil))
            return
        }

        let ranFor = managed.startedAt.map { Date.now.timeIntervalSince($0) } ?? 0
        let stableSeconds = Double(policy.stableAfter.components.seconds)
        managed.quickRestarts = ranFor >= stableSeconds ? 1 : managed.quickRestarts + 1

        if managed.quickRestarts > policy.maximumQuickRestarts {
            managed.state = .failed(reason: "The service stopped \(policy.maximumQuickRestarts) times within a short time. \(end.lastEndText) See \(managed.definition.logFile.path(percentEncoded: false)).")
            services[id] = managed
            report(id, pid: pid, .ended(end, restartAttempt: nil))
            return
        }

        let attempt = managed.quickRestarts
        managed.state = .restarting(attempt: attempt)
        services[id] = managed
        report(id, pid: pid, .ended(end, restartAttempt: attempt))

        try? await Task.sleep(for: policy.delay(forAttempt: attempt))

        guard let current = services[id], !current.stopping, case .restarting = current.state else {
            return
        }

        try? launch(id)
    }

    private func markStopped(_ id: String) {
        guard var managed = services[id] else {
            return
        }

        managed.process = nil
        setStopped(&managed, id)
    }

    private func setStopped(_ managed: inout Managed, _ id: String) {
        let stopReport = managed.stopReport

        managed.state = .stopped
        managed.stopReport = nil
        services[id] = managed

        if let stopReport {
            report(id, pid: stopReport.pid, .stopped(cause: stopReport.cause))
        }
    }

}

public enum LogFile {
    // Programs can share one log. With O_APPEND each write goes to the end of the file, so no
    // program writes over the output of another program.
    public static func openForAppending(_ file: URL) throws -> FileHandle {
        FileHandle(fileDescriptor: try AppendingFile.open(file, mode: 0o644), closeOnDealloc: true)
    }
}

// Every child process starts with this environment, not with the environment of nexusd. So a
// PATH or a setting such as MYSQL_HOME from the shell of the user cannot change a service.
public enum ChildEnvironment {
    public static let path = "/usr/bin:/bin:/usr/sbin:/sbin"

    public static func base() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment

        return [
            "PATH": path,
            "HOME": inherited["HOME"] ?? NSHomeDirectory(),
            "TMPDIR": inherited["TMPDIR"] ?? NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
        ]
    }
}
