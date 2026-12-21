import Foundation
import Synchronization
import Testing
@testable import NexusEngine

struct InstallFolderQueueTests {
    @Test(.timeLimit(.minutes(1)))
    func aWaitingVendorGoesBeforeAWaitingNodeModulesAndEqualRanksKeepTheirOrder() async throws {
        let queue = InstallFolderQueue()
        let order = Mutex<[String]>([])
        let release = Mutex(false)

        let first = Task {
            try await queue.run(rank: 1) {
                while !release.withLock({ $0 }) {
                    usleep(1000)
                }

                order.withLock { $0.append("first") }
            }
        }

        try await Task.sleep(for: .milliseconds(50))

        var waiting: [Task<Void, any Error>] = []

        for (name, rank) in [("node_modules of 1", 1), ("vendor of 2", 0), ("node_modules of 2", 1), ("vendor of 3", 0)] {
            waiting.append(Task { try await queue.run(rank: rank) { order.withLock { $0.append(name) } } })
            try await Task.sleep(for: .milliseconds(20))
        }

        release.withLock { $0 = true }
        try await first.value

        for task in waiting {
            try await task.value
        }

        #expect(order.withLock { $0 } == ["first", "vendor of 2", "vendor of 3", "node_modules of 1", "node_modules of 2"])
    }

    @Test func aWorkThatFailsGivesTheTurnToTheNext() async throws {
        let queue = InstallFolderQueue()

        await #expect(throws: CancellationError.self) {
            try await queue.run(rank: 0) { throw CancellationError() }
        }

        #expect(try await queue.run(rank: 0) { 7 } == 7)
    }
}
