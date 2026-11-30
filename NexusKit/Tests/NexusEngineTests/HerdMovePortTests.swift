import Darwin
import Foundation
import NexusCore
import Testing
@testable import NexusEngine

// The ports of the move from Herd (group 12, A2). A run that stops keeps the moved ports in
// state.json, and the next run or the stop itself gives them back.
extension NexusEngineTests {
    @Test func theOldPortOfAServerCountsAlsoWithoutAPortKey() {
        let withoutPort = ["DB_CONNECTION": "mysql", "DB_DATABASE": "shop", "CACHE_STORE": "redis"]
        let remote = ["DB_CONNECTION": "mysql", "DB_HOST": "db.example.com", "DB_PORT": "3306"]
        let postgres = ["DB_CONNECTION": "pgsql", "DB_PORT": "5433"]
        let sqlite = ["DB_CONNECTION": "sqlite", "REDIS_PORT": "6380"]

        #expect(NexusEngine.envPort(withoutPort, of: "mysql-8.4") == 3306)
        #expect(NexusEngine.envPort(withoutPort, of: "mariadb-11.8") == 3306)
        #expect(NexusEngine.envPort(withoutPort, of: "redis-8.2") == 6379)
        #expect(NexusEngine.envPort(remote, of: "mysql-8.4") == nil)
        #expect(NexusEngine.envPort(postgres, of: "postgresql-18") == 5433)
        #expect(NexusEngine.envPort(postgres, of: "mysql-8.4") == nil)
        #expect(NexusEngine.envPort(sqlite, of: "redis-8.2") == 6380)
    }

    @Test func aMoveAsideKeepsTheStandardPortInTheStateAndAMoveBackRemovesIt() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let standard = freePortAboveNexus()
        var state = EngineState()
        state.ports["mysql-8.4"] = standard
        let engine = try makeSiteEngine(root: root, state: state, runtimes: [("mysql", "8.4")])
        let log = root.appending(path: "move.log")
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let record = HerdMoveRecord()

        let free = try await engine.herdMoveAside("mysql-8.4", standard: standard, source: .herd, log: log, record: record)

        #expect(free != standard)
        #expect(await engine.stateStore.current().ports["mysql-8.4"] == free)
        #expect(await engine.stateStore.current().movedPorts == ["mysql-8.4": standard])
        #expect(record.current.movedPorts == ["mysql-8.4": standard])

        try await engine.herdMovePort("mysql-8.4", standard, keeping: nil, source: .herd, log: log, record: record)

        #expect(await engine.stateStore.current().ports["mysql-8.4"] == standard)
        #expect(await engine.stateStore.current().movedPorts.isEmpty)
        #expect(record.current.movedPorts.isEmpty)
    }

    @Test func aStoppedMoveGivesBackAFreeStandardPortAndKeepsAPortThatIsInUse() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mysqlStandard = freePortAboveNexus()
        let redisStandard = freePortAboveNexus()
        let mysqlAside = freePortAboveNexus()
        let redisAside = freePortAboveNexus()
        var state = EngineState()
        state.ports = ["mysql-8.4": mysqlAside, "redis-8": redisAside]
        state.movedPorts = ["mysql-8.4": mysqlStandard, "redis-8": redisStandard]
        let engine = try makeSiteEngine(root: root, state: state, runtimes: [("mysql", "8.4"), ("redis", "8")])
        let log = root.appending(path: "move.log")
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let record = HerdMoveRecord()
        record.update { $0.movedPorts = state.movedPorts }
        let other = try listen(on: redisStandard)
        defer { close(other) }

        await engine.herdMoveGiveBackPorts(.herd, log: log, record: record)

        let after = await engine.stateStore.current()
        #expect(after.ports["mysql-8.4"] == mysqlStandard)
        #expect(after.ports["redis-8"] == redisAside)
        #expect(after.movedPorts == ["redis-8": redisStandard])
        #expect(record.current.notes == [
            "mysql-8.4 has port \(mysqlStandard) again.",
            "redis-8 keeps port \(redisAside), because port \(redisStandard) is still in use, for example by Herd. The next move gives it port \(redisStandard) again.",
        ])
    }

    @Test func aFreePortOfTheMoveSkipsThePortOfAStoppedService() async throws {
        let root = shortTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = freePortAboveNexus()
        var state = EngineState()
        state.ports["postgresql-19"] = start
        let engine = try makeSiteEngine(root: root, state: state, runtimes: [("postgresql", "19")])

        let free = await engine.herdMoveFreePort(from: start)

        #expect(free != start)
        #expect(free > start)
    }
}
