import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor
import NexusTestSupport
import Testing
@testable import NexusEngine

// The list, the days and the order of the restore points, with real files of SQLite. The other kinds of
// databases need a server, and docs/large-databases-test has the tests with those.
@Suite(.serialized)
struct RestorePointEngineTests {
    private struct Fixture {
        let root: URL
        let engine: NexusEngine
        let file: String
        var target: RestorePointTarget { .file(path: file) }

        func end() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func fixture(state: EngineState = EngineState(), runtimes: [(name: String, line: String)] = []) async throws -> Fixture {
        let root = URL(filePath: RealPath.of(FileManager.default.temporaryDirectory), directoryHint: .isDirectory).appending(path: "nx-points-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let engine = try NexusEngineTests().makeSiteEngine(root: root, state: state, runtimes: runtimes)
        let file = root.appending(path: "database.sqlite").path(percentEncoded: false)

        try await sqlite(file, "PRAGMA journal_mode=WAL; CREATE TABLE orders (id INTEGER PRIMARY KEY, title TEXT); INSERT INTO orders (title) VALUES ('first'), ('second');")
        return Fixture(root: root, engine: engine, file: file)
    }

    @discardableResult
    private func sqlite(_ file: String, _ sql: String) async throws -> String {
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/sqlite3"), arguments: ["-batch", "-init", "/dev/null", file, sql])).trimmed
    }

    private func titles(_ file: String) async throws -> String {
        try await sqlite(file, "SELECT group_concat(title, ',') FROM orders")
    }

    @Test func goingBackKeepsTheStateOfNow() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: " Before the upgrade ", reason: .user)
        try await sqlite(fixture.file, "DELETE FROM orders; INSERT INTO orders (title) VALUES ('later')")

        let result = try await fixture.engine.goBack(to: saved.point.id)
        let undo = try #require(result.undo)

        #expect(saved.point.name == "Before the upgrade")
        #expect(saved.point.number == 1)
        #expect(saved.point.keptUntil == nil)
        #expect(try await titles(fixture.file) == "first,second")
        #expect(undo.name == "Before going back")
        #expect(undo.number == 2)
        #expect(undo.keptUntil != nil)

        _ = try await fixture.engine.goBack(to: undo.id)

        #expect(try await titles(fixture.file) == "later")
        #expect(await fixture.engine.restorePointList(fixture.target).points.map(\.number) == [3, 2, 1])
    }

    @Test func aDatabaseThatIsGoneComesBackWithoutAnUndo() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .command("wp db drop"))
        try FileManager.default.removeItem(atPath: fixture.file)

        let result = try await fixture.engine.goBack(to: saved.point.id)

        #expect(result.undo == nil)
        #expect(result.point.name == "Before wp db drop")
        #expect(try await titles(fixture.file) == "first,second")
    }

    @Test func aLinkAndItsFileHaveOneList() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let link = fixture.root.appending(path: "link.sqlite").path(percentEncoded: false)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: fixture.file)
        _ = try await fixture.engine.saveRestorePoint(.file(path: link), name: "Through the link", reason: .user)

        #expect(await fixture.engine.restorePointList(fixture.target).points.map(\.name) == ["Through the link"])
        #expect(await fixture.engine.restorePointList(.file(path: link)).points.count == 1)
    }

    @Test func aDamagedPointChangesNothing() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .user)
        let point = await fixture.engine.restorePointStore.folder(saved.point.id).appending(path: SQLitePointEngine.pointFile)
        try Data("no database".utf8).write(to: point)
        try await sqlite(fixture.file, "INSERT INTO orders (title) VALUES ('later')")

        await #expect(throws: (any Error).self) { try await fixture.engine.goBack(to: saved.point.id) }
        #expect(try await titles(fixture.file) == "first,second,later")
    }

    @Test func onlyThePointsOfNexusAndAgentsGoByThemselves() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        for reason in [RestorePointReason.user, .agent(name: "Claude Code"), .daily] {
            _ = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: reason)
        }

        await fixture.engine.removeOldRestorePoints(days: 7, now: .now.addingTimeInterval(6 * 86_400))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await fixture.engine.restorePointList(nil).points.count == 3)

        await fixture.engine.removeOldRestorePoints(days: 7, now: .now.addingTimeInterval(8 * 86_400))

        #expect(await waitUntil { await fixture.engine.restorePointList(nil).points.map(\.reason) == [.user] })
    }

    @Test func theNewestTenBeforeACommandStay() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        for _ in 1...12 {
            _ = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .command("php artisan migrate:fresh"))
        }

        #expect(await waitUntil { await fixture.engine.restorePointList(nil).points.map(\.number) == Array((3...12).reversed()) })
    }

    @Test func aPointStaysWhenTheUserAsksForIt() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .daily)
        _ = try await fixture.engine.setStays(true, restorePoint: saved.point.id)
        await fixture.engine.removeOldRestorePoints(days: 7, now: .now.addingTimeInterval(30 * 86_400))
        try await Task.sleep(for: .milliseconds(200))

        #expect(await fixture.engine.restorePointList(nil).points.map(\.keptUntil) == [nil])
    }

    @Test func anotherNexusdReadsThePointsFromTheDisk() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: "Kept", reason: .user)
        let next = try NexusEngineTests().makeSiteEngine(root: fixture.root)
        await next.readRestorePoints()

        #expect(await next.restorePointList(nil).points.map(\.id) == [saved.point.id])
    }

    @Test func removingAPointRemovesItsFolder() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .user)
        let folder = await fixture.engine.restorePointStore.folder(saved.point.id).path(percentEncoded: false)
        _ = try await fixture.engine.removeRestorePoint(saved.point.id)

        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(await fixture.engine.restorePointList(nil).points.isEmpty)
        await #expect(throws: (any Error).self) { try await fixture.engine.goBack(to: saved.point.id) }
    }

    @Test func anExportReplacesAnOlderFileAndLeavesNoOther() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let folder = fixture.root.appending(path: "exports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "shop.sqlite").path(percentEncoded: false)
        try Data("older".utf8).write(to: URL(filePath: file))

        let saved = try await fixture.engine.saveRestorePoint(fixture.target, name: nil, reason: .user)
        try await sqlite(fixture.file, "DELETE FROM orders")

        let exported = try await fixture.engine.exportDatabase(DatabaseExport(source: .restorePoint(id: saved.point.id), file: file, format: .sqlite))

        #expect(exported.bytes > 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) == ["shop.sqlite"])
        #expect(try await titles(file) == "first,second")

        await #expect(throws: (any Error).self) {
            try await fixture.engine.exportDatabase(DatabaseExport(source: .database(fixture.target), file: file, format: .sql))
        }
    }

    @Test func aFullDiskStopsTheExportBeforeItStarts() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        await fixture.engine.useFreeDiskSpace(1_000_000)

        await #expect(throws: (any Error).self) {
            try await fixture.engine.exportDatabase(DatabaseExport(source: .database(fixture.target), file: fixture.root.appending(path: "copy.sqlite").path(percentEncoded: false), format: .sqlite))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "copy.sqlite").path(percentEncoded: false)))
    }

    private func record(of instance: String, kind: DatabaseKind, reason: RestorePointReason, content: PointContent? = nil, clone: String? = nil) -> RestorePointRecord {
        RestorePointRecord(id: UUID().uuidString, number: 1, name: "Point", target: .server(.instance(instance), database: "shop"), kind: kind, reason: reason, saved: .now, stays: reason == .user, content: content, clone: clone)
    }

    private func add(_ record: RestorePointRecord, to engine: NexusEngine) async throws {
        _ = try await engine.restorePointStore.createFolder(record.id)
        try await engine.restorePointStore.write(record)
        await engine.readRestorePoints()
    }

    @Test func aFileThatFailsKeepsItsCloneForTheNextTry() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let clone = fixture.root.appending(path: "clone", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        let record = record(of: "mysql-8.4", kind: .mysql, reason: .command("php artisan migrate:fresh"), clone: clone.path(percentEncoded: false))
        try await add(record, to: fixture.engine)

        for _ in 1...2 {
            await fixture.engine.resumeRestorePointWrites(days: 7)
            #expect(await fixture.engine.restorePointList(nil).points.map(\.state) == [.writing])
            #expect(await waitUntil { await fixture.engine.restorePointList(nil).points.map(\.state) != [.writing] })
        }

        await fixture.engine.resumeRestorePointWrites(days: 7, now: .now.addingTimeInterval(8 * 86_400))
        #expect(await fixture.engine.restorePointList(nil).points.map(\.state) != [.writing])

        let kept = await fixture.engine.restorePointStore.records()
        #expect(kept.map(\.clone) == [record.clone])
        #expect(kept.map(\.failure) == ["Nexus has no database instance mysql-8.4. Install it again. \(RestorePointText.triesAgain)"])
        #expect(FileManager.default.fileExists(atPath: clone.path(percentEncoded: false)))
    }

    @Test func aSecondStartOfTheSameFileChangesNothing() async throws {
        let fixture = try await fixture()
        defer { fixture.end() }

        let record = record(of: "mysql-8.4", kind: .mysql, reason: .user, clone: fixture.root.path(percentEncoded: false))
        try await add(record, to: fixture.engine)

        let areTheSame = await fixture.engine.startsOneWrite(of: record)

        #expect(areTheSame)
    }

    @Test func aStoppedServerDoesNotStartForAnOldPoint() async throws {
        let fixture = try await fixture(runtimes: [("postgresql", "17")])
        defer { fixture.end() }
        let record = record(of: "postgresql-17", kind: .postgresql, reason: .daily, content: PointContent(database: "nexus_point_0a1b2c3d"))
        try await add(record, to: fixture.engine)

        await fixture.engine.removeOldRestorePoints(days: 7, now: .now.addingTimeInterval(8 * 86_400))
        try await Task.sleep(for: .milliseconds(300))

        #expect(await fixture.engine.restorePointList(nil).points.map(\.id) == [record.id])
        #expect(await fixture.engine.stateStore.current().enabledServices.isEmpty)
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 1...100 {
            if await condition() {
                return true
            }

            try? await Task.sleep(for: .milliseconds(50))
        }

        return false
    }
}

struct RestorePointNameTests {
    @Test func aHelperDatabaseHasItsOwnFormOfName() {
        let id = HelperDatabase.newID()

        #expect(HelperDatabase.isHelper("nexus_new_\(id)"))
        #expect(HelperDatabase.isHelper("nexus_point_0a1b2c3d"))
        #expect(!HelperDatabase.isHelper("nexus_new_shop"))
        #expect(!HelperDatabase.isHelper("nexus_old_0a1b2c3d4"))
        #expect(!HelperDatabase.isHelper("shop"))
    }

    @Test func theFolderOfADatabaseOfMySQL() {
        #expect(MySQLPointEngine.folderName(of: "shop_2") == "shop_2")
        #expect(MySQLPointEngine.folderName(of: "shop-test") == "shop@002dtest")
    }

    @Test func theDaysOfAPointCountFromTheEndOfItsWorkspace() {
        let saved = Date(timeIntervalSince1970: 1_000_000)
        var record = RestorePointRecord(id: "1", number: 1, name: "Point", target: .file(path: "/a.sqlite"), kind: nil, reason: .user, saved: saved, stays: true)

        #expect(record.end(days: 7) == nil)

        record.stays = false
        #expect(record.end(days: 7) == saved.addingTimeInterval(7 * 86_400))

        record.workspaceGone = saved.addingTimeInterval(86_400)
        #expect(record.end(days: 7) == saved.addingTimeInterval(8 * 86_400))
    }
}

extension NexusEngine {
    func useFreeDiskSpace(_ bytes: Int64) {
        freeDiskSpace = { _ in bytes }
    }

    func startsOneWrite(of record: RestorePointRecord) -> Bool {
        writeFromClone(record)
        let first = restorePointWrites[record.id]
        resumeRestorePointWrites(days: 7)

        return first != nil && restorePointWrites[record.id] == first
    }
}
