import Foundation
import NexusCore
import Testing
@testable import NexusEngine

struct EngineStateStoreTests {
    private func files(in root: URL) -> (state: URL, backup: URL) {
        let config = NexusPaths(root: root).config

        return (config.appending(path: "state.json"), config.appending(path: "state.backup.json"))
    }

    @Test func aSaveWritesTheSameBytesToTheStateAndToItsBackup() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EngineStateStore(paths: NexusPaths(root: root))
        let (state, backup) = files(in: root)

        try await store.update { $0.ports["redis-8.2"] = 6379 }
        try await store.update { $0.ports["mysql-8.4"] = 3306 }

        #expect(try Data(contentsOf: state) == Data(contentsOf: backup))
        #expect(EngineStateStore.load(from: state, backup: backup)?.ports == ["redis-8.2": 6379, "mysql-8.4": 3306])
    }

    @Test func aStateThatAStopCutOffGivesTheStateOfTheBackupAndKeepsTheCutOffFile() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EngineStateStore(paths: NexusPaths(root: root))
        let (state, backup) = files(in: root)
        try await store.update { $0.ports["mysql-8.4"] = 3306 }
        let saved = try Data(contentsOf: state)

        try saved.prefix(saved.count / 2).write(to: state)

        let loaded = EngineStateStore(paths: NexusPaths(root: root))
        let kept = try FileManager.default.contentsOfDirectory(atPath: state.deletingLastPathComponent().path(percentEncoded: false)).filter { $0.hasPrefix("state.unreadable-") }

        #expect(await loaded.current().ports == ["mysql-8.4": 3306])
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: backup) == saved)
    }

    @Test func aBackupThatAStopCutOffLeavesTheStateAsItIs() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EngineStateStore(paths: NexusPaths(root: root))
        let (state, backup) = files(in: root)
        try await store.update { $0.ports["mysql-8.4"] = 3306 }
        let saved = try Data(contentsOf: backup)

        try saved.prefix(10).write(to: backup)

        #expect(await EngineStateStore(paths: NexusPaths(root: root)).current().ports == ["mysql-8.4": 3306])
        #expect(EngineStateStore.load(from: state, backup: backup)?.ports == ["mysql-8.4": 3306])
    }

    @Test func aMissingStateGivesANewStateAlsoWithABackup() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EngineStateStore(paths: NexusPaths(root: root))
        let (state, _) = files(in: root)
        try await store.update { $0.ports["mysql-8.4"] = 3306 }

        try FileManager.default.removeItem(at: state)

        #expect(await EngineStateStore(paths: NexusPaths(root: root)).current().ports.isEmpty)
    }
}
