import Foundation
import NexusCore
import NexusRuntime

// A clone of the data folder of an instance that no workspace has yet. Its folder is
// <workspace data>/spare-<id>/<instance>.
struct SpareClone {
    let folder: String
    let madeAt: ContinuousClock.Instant
}

// Spare clones (issue #24). The starts of new workspaces run one at a time, and each start of a
// workspace with MySQL or MariaDB freezes the instance for its clone. The freeze waits until the
// instance writes nothing. On a busy Mac that wait was about half of each start. So one freeze also
// makes clones for the new workspaces of the same site that wait for their start, and their starts
// take such a spare without a freeze. The freeze counts these workspaces after each clone, because
// Nexus can add a workspace during the wait. A spare holds the data of the moment of its freeze. So
// it goes when it is older than spareCloneAge, at an update of its instance and at a start of
// nexusd. No record names a spare. So a stop of nexusd leaves its folder, and the next start deletes
// it.
extension NexusEngine {
    static let spareCloneAge: Duration = .seconds(30)
    static let mostSpareClones = 8
    private static let sparePrefix = "spare-"

    // The new workspaces of this site that wait for a clone of this instance, without the workspace
    // of this start. A workspace with a complete server of the instance needs no clone. A spare
    // that exists counts as one clone already.
    func neededSpareClones(of instance: String, key: String, workspace: String) async -> Int {
        let waiting = (await stateStore.current().worktrees[key]?.workspaces ?? []).filter { record in
            record.name != workspace
                && record.state == .preparing
                && !record.servers.contains { $0.instance == instance && $0.isComplete }
        }

        return min(Self.mostSpareClones, max(0, waiting.count - freshSpareClones(of: instance).count))
    }

    // The folder of one more spare, or nil when the freeze made a spare for each workspace that
    // waits. The freeze asks after each clone. So a workspace that Nexus adds while the freeze
    // waits for the instance counts too.
    func nextSpareCloneFolder(of instance: String, key: String, workspace: String, made: Int) async -> String? {
        guard await neededSpareClones(of: instance, key: key, workspace: workspace) > made else {
            return nil
        }

        return spareCloneFolder(of: instance)
    }

    func spareCloneFolder(of instance: String) -> String {
        paths.workspaceData
            .appending(path: "\(Self.sparePrefix)\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: instance, directoryHint: .isDirectory)
            .path(percentEncoded: false)
    }

    func keepSpareClones(_ folders: [String], of instance: String) {
        guard !folders.isEmpty else {
            return
        }

        let now = ContinuousClock.now

        spareClones[instance, default: []] += folders.map { SpareClone(folder: RealPath.trimmed($0), madeAt: now) }

        // A spare that no start takes goes after its time.
        Task { [weak self] in
            try? await Task.sleep(for: Self.spareCloneAge + .seconds(1))
            await self?.discardOldSpareClones()
        }
    }

    // Moves a fresh spare to the folder of the new clone. Returns false when no spare is there or
    // the move fails. A move within one disk takes no time.
    func takeSpareClone(of instance: String, to target: String) -> Bool {
        discardOldSpareClones()

        guard var spares = spareClones[instance], !spares.isEmpty else {
            return false
        }

        let spare = spares.removeFirst()
        spareClones[instance] = spares.isEmpty ? nil : spares

        do {
            try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: spare.folder, toPath: target)
            try? FileManager.default.removeItem(atPath: (spare.folder as NSString).deletingLastPathComponent)
            return true
        } catch {
            Self.deleteSpareFolders([spare])
            return false
        }
    }

    // An update replaces the program of the instance. A spare of the older program stays out.
    func discardSpareClones(of instance: String) {
        Self.deleteSpareFolders(spareClones.removeValue(forKey: instance) ?? [])
    }

    func discardOldSpareClones() {
        let now = ContinuousClock.now
        var old: [SpareClone] = []

        for (instance, spares) in spareClones {
            old += spares.filter { now - $0.madeAt > Self.spareCloneAge }
            let fresh = spares.filter { now - $0.madeAt <= Self.spareCloneAge }
            spareClones[instance] = fresh.isEmpty ? nil : fresh
        }

        Self.deleteSpareFolders(old)
    }

    private func freshSpareClones(of instance: String) -> [SpareClone] {
        let now = ContinuousClock.now

        return (spareClones[instance] ?? []).filter { now - $0.madeAt <= Self.spareCloneAge }
    }

    // A clone can hold many files. So the delete runs outside the actor.
    private static func deleteSpareFolders(_ spares: [SpareClone]) {
        let folders = spares.map { ($0.folder as NSString).deletingLastPathComponent }

        guard !folders.isEmpty else {
            return
        }

        Task.detached {
            folders.forEach { try? FileManager.default.removeItem(atPath: $0) }
        }
    }

    static func isSpareCloneFolder(_ name: String) -> Bool {
        name.hasPrefix(sparePrefix)
    }
}
