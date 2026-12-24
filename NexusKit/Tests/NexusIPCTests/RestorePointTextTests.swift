import Foundation
import NexusCore
import Testing
@testable import NexusIPC

struct RestorePointTextTests {
    private static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        Self.calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func point(saved: Date, keptUntil: Date? = nil, reason: RestorePointReason = .user, target: RestorePointTarget = .server(.instance("mysql-8.4"), database: "shop")) -> RestorePoint {
        RestorePoint(id: "1", number: 1, name: "Before the upgrade", target: target, reason: reason, saved: saved, keptUntil: keptUntil)
    }

    @Test func theMomentOfAPoint() {
        let now = date(23, 14, 30)

        #expect(RestorePointText.saved(date(23, 14, 2), now: now, calendar: Self.calendar) == "Today at 14:02")
        #expect(RestorePointText.saved(date(22, 9, 0), now: now, calendar: Self.calendar) == "Yesterday at 09:00")
        #expect(RestorePointText.saved(date(12, 9, 5), now: now, calendar: Self.calendar) == "12 December at 09:05")
        #expect(RestorePointText.savedShort(date(23, 14, 2), now: now, calendar: Self.calendar) == "Today 14:02")
    }

    @Test func theDetailsNameTheAgent() {
        let now = date(23, 14, 30)
        let ofAgent = point(saved: date(22, 11, 20), keptUntil: date(29, 11, 20), reason: .agent(name: "Claude Code"))

        #expect(RestorePointText.details(ofAgent, now: now, calendar: Self.calendar) == "Yesterday at 11:20 · by Claude Code · kept until 29 December")
        #expect(RestorePointText.details(point(saved: date(22, 16, 45)), now: now, calendar: Self.calendar) == "Yesterday at 16:45 · kept until you remove it")
    }

    @Test func theQuestionAndTheEnd() {
        let now = date(23, 14, 30)
        let old = point(saved: date(23, 14, 2))

        #expect(RestorePointText.question(old, now: now, calendar: Self.calendar) == "shop gets the data of today at 14:02 again.")
        #expect(RestorePointText.wentBack(old, undo: nil, now: now, calendar: Self.calendar) == "shop has the data of today at 14:02 again.")
        #expect(RestorePointText.wentBack(old, undo: old, now: now, calendar: Self.calendar) == "shop has the data of today at 14:02 again. To undo this, go back to \"Before the upgrade\".")
    }

    @Test func theNameOfAnExport() {
        let now = date(3, 14, 30)

        #expect(RestorePointText.exportName(.server(.instance("mysql-8.4"), database: "shop"), format: .sqlGzip, date: now, calendar: Self.calendar) == "shop-2026-12-03.sql.gz")
        #expect(RestorePointText.exportName(.file(path: "/Sites/shop/database/database.sqlite"), format: .sqlite, date: now, calendar: Self.calendar) == "database-2026-12-03.sqlite")
    }
}
