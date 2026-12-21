import Darwin

// The workers of nginx around a reload. After SIGHUP the master reads the new configuration and
// starts new workers. It waits 100 ms and only then tells the old workers to stop. In that time an
// old worker can still accept a connection. An old worker does not know a site that the reload
// added. So the default server refuses the TLS connection, and the client gets no answer. An old
// worker that got the signal closes its ports and shows "is shutting down" in its title. It stays
// until its last request has ended.
public enum NginxWorkers {
    private static let workerTitle = "nginx: worker process"
    private static let stoppingTitle = "is shutting down"

    // The workers of this master that accept connections.
    public static func accepting(of master: pid_t) -> Set<pid_t> {
        Set(children(of: master).filter { worker in
            ProcessArguments.arguments(of: worker)?.first.map(accepts(title:)) ?? false
        })
    }

    // True when a new worker runs and no worker from before the reload accepts connections.
    public static func servesOnlyNewConfiguration(master: pid_t, before: Set<pid_t>) -> Bool {
        let now = accepting(of: master)

        return !now.isEmpty && now.isDisjoint(with: before)
    }

    static func accepts(title: String) -> Bool {
        title.hasPrefix(workerTitle) && !title.contains(stoppingTitle)
    }

    // macOS can give numbers that are no child of this parent, such as 0 for an empty place. So
    // the process table confirms each number.
    static func children(of parent: pid_t) -> [pid_t] {
        var numbers = [pid_t](repeating: 0, count: 1024)
        let found = proc_listchildpids(parent, &numbers, Int32(numbers.count * MemoryLayout<pid_t>.size))

        return numbers.prefix(Int(max(found, 0))).filter { $0 > 0 && ProcessTable.entry(of: $0)?.parent == parent }
    }
}
