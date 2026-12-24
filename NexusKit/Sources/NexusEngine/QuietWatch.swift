import Foundation
import NexusCore
import NexusRuntime
import Synchronization

// Stops work that shows no progress for some time. mysqldump never ends when the text of an event has
// ;; in it. It then uses a full core and writes nothing.
final class QuietWatch: Sendable {
    private let limit: Duration
    // This clock stands still while the Mac sleeps, as the program does.
    private let last = Mutex(SuspendingClock.now)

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

                    guard SuspendingClock.now < end else {
                        return false
                    }

                    try await Task.sleep(until: end, clock: .suspending)
                }
            }

            defer { group.cancelAll() }

            guard try await group.next() == true else {
                throw RuntimeError.unsupported(quiet())
            }
        }
    }
}
