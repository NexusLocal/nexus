import Foundation
import NexusCore
import NexusRuntime
import Synchronization

// Stops work that shows no progress for some time. mysqldump never ends when the text of an event has
// ;; in it. It then uses a full core and writes nothing.
final class QuietWatch: Sendable {
    private let limit: Duration
    private let last = Mutex(ContinuousClock.now)

    init(limit: Duration) {
        self.limit = limit
    }

    func sawBytes() {
        last.withLock { $0 = .now }
    }

    func run(quiet: @escaping @Sendable () -> String, _ work: @escaping @Sendable () async throws -> Void) async throws {
        sawBytes()

        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await work()
                return true
            }

            group.addTask { [self] in
                while true {
                    let end = last.withLock { $0 } + limit

                    guard ContinuousClock.now < end else {
                        return false
                    }

                    try await Task.sleep(until: end, clock: .continuous)
                }
            }

            defer { group.cancelAll() }

            guard try await group.next() == true else {
                throw RuntimeError.unsupported(quiet())
            }
        }
    }
}
