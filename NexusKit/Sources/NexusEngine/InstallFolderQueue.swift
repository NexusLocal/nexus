import Foundation

// One clone of an install folder at a time on this Mac, and vendor/ first (issue #25). APFS runs a
// large clone and the other file work of the disk one after the other anyway. Without the queue the
// clone of node_modules/ of one workspace came before vendor/ of the next workspace, and an agent
// in the next worktree waits for vendor/. A turn with a lower rank comes first. Turns with the
// same rank keep their order.
actor InstallFolderQueue {
    private var isBusy = false
    private var waiting: [(rank: Int, number: Int, resume: CheckedContinuation<Void, Never>)] = []
    private var number = 0

    // The work runs outside the queue, in the task of the caller. So a turn of a lower rank can
    // still join the list while a clone runs.
    nonisolated func run<Result: Sendable>(rank: Int, _ work: () throws -> Result) async throws -> Result {
        await turn(rank: rank)

        do {
            let result = try work()
            await done()
            return result
        } catch {
            await done()
            throw error
        }
    }

    private func turn(rank: Int) async {
        guard isBusy else {
            isBusy = true
            return
        }

        number += 1
        let ticket = number

        await withCheckedContinuation { resume in
            waiting.append((rank, ticket, resume))
        }
    }

    private func done() {
        guard let next = waiting.indices.min(by: { (waiting[$0].rank, waiting[$0].number) < (waiting[$1].rank, waiting[$1].number) }) else {
            isBusy = false
            return
        }

        waiting.remove(at: next).resume.resume()
    }
}
