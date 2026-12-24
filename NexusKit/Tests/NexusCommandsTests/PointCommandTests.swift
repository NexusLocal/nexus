import Foundation
import NexusCore
import NexusIPC
import Testing
@testable import NexusCommands

struct PointCommandTests {
    @Test func theListHasAColumnForEachFact() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Amsterdam"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 15)))
        let target = RestorePointTarget.server(.instance("mysql-8.4"), database: "shop")
        let points = [
            RestorePoint(id: "b", number: 12, name: "Before php artisan migrate:fresh", target: target, reason: .command("php artisan migrate:fresh"), saved: now.addingTimeInterval(-3600), keptUntil: now.addingTimeInterval(7 * 86_400), bytes: 158_000_000),
            RestorePoint(id: "a", number: 3, name: "Upgrade", target: target, reason: .user, saved: now.addingTimeInterval(-86_400), state: .writing),
        ]

        #expect(Database.Point.List.table(points, now: now, calendar: calendar) == [
            "#   Saved            Name                              Size       Kept until",
            "12  Today 14:00      Before php artisan migrate:fresh  158 MB     30 December",
            "3   Yesterday 15:00  Upgrade                           Not ready  You remove it",
        ])
    }

    @Test func theNewestPointIsNeverSkippedForAnOlderOne() {
        func problem(_ state: RestorePointState) -> String? {
            PointDatabaseOptions.problem(ofNewest: RestorePoint(id: "a", number: 4, name: "Huge", target: .file(path: "/a.sqlite"), reason: .user, saved: .now, state: state))
        }
        let older = "To go back to an older one, give its number. See: nexus db point list"

        #expect(problem(.ready) == nil)
        #expect(problem(.writing) == "Nexus still makes the file of the newest restore point, 4 \"Huge\". Go back when it is ready. \(older)")
        #expect(problem(.failed(message: "The disk is full.")) == "Nexus did not make the file of the newest restore point, 4 \"Huge\". The disk is full. \(older)")
    }

    @Test func theEndOfTheFileNameGivesTheFormat() {
        let postgresql = ExportFormat.formats(of: .postgresql)

        #expect(Database.Export.format(of: "/tmp/shop.sql.gz", in: postgresql) == .sqlGzip)
        #expect(Database.Export.format(of: "/tmp/shop.SQL", in: postgresql) == .sql)
        #expect(Database.Export.format(of: "/tmp/shop.dump", in: postgresql) == .postgresqlArchive)
        #expect(Database.Export.format(of: "/tmp/shop.dump", in: ExportFormat.formats(of: .mysql)) == nil)
        #expect(Database.Export.format(of: "/tmp/shop.archive.gz", in: ExportFormat.formats(of: .mongodb)) == .mongodbArchive)
        #expect(Database.Export.format(of: "/tmp/shop", in: postgresql) == nil)
    }
}
