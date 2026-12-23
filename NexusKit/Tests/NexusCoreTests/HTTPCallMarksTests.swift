import Foundation
import NexusCore
import Testing

struct HTTPCallMarksTests {
    private static let rates = "https://api.example/rates"

    private func call(_ seq: Int, method: String = "GET", _ address: String = rates, milliseconds: Double? = 90, detail: String? = "200") -> CaughtDump {
        CaughtDump(requestID: "a1", seq: seq, time: Date(timeIntervalSince1970: 0), kind: .http, label: method, text: address, milliseconds: milliseconds, detail: detail)
    }

    private func rows(of calls: [CaughtDump]) -> [HTTPCallRow<CaughtDump>] {
        HTTPCallRow.rows(of: calls, marks: HTTPCallMarks(calls)) { call in call }
    }

    @Test(arguments: [
        ("200", false, .success),
        ("204", false, .success),
        ("302", false, .neutral),
        ("101", false, .neutral),
        ("400", true, .warning),
        ("404", true, .warning),
        ("499", true, .warning),
        ("500", true, .error),
        ("503", true, .error),
        ("no answer", true, .error),
        ("not awaited", false, .neutral),
        ("later", false, .neutral),
        (nil, false, .neutral),
    ] as [(String?, Bool, HTTPStatusTone)])
    func theStatusGivesItsTextItsColorAndIfTheCallFailed(detail: String?, isFailed: Bool, tone: HTTPStatusTone) {
        let status = HTTPCallStatus(detail)

        #expect(status.text == detail)
        #expect(status.isFailed == isFailed)
        #expect(status.tone == tone)
    }

    @Test func aFailedCallHasAStatusOf400OrHigherOrNoAnswer() {
        let calls = [call(1, "https://a.example/", detail: "399"), call(2, "https://b.example/", detail: "400"), call(3, "https://c.example/", detail: "no answer")]

        let marks = HTTPCallMarks(calls)

        #expect(calls.map { call in marks.marks(of: call) } == [[], [.failed], [.failed]])
    }

    @Test func aCallOf1SecondOrMoreIsSlow() {
        let calls = [call(1, "https://a.example/", milliseconds: 999.9), call(2, "https://b.example/", milliseconds: 1000), call(3, "https://c.example/", milliseconds: nil)]

        let marks = HTTPCallMarks(calls)

        #expect(calls.map { call in marks.marks(of: call) } == [[], [.slow], []])
    }

    @Test func onlyAGetToTheSameAddressIsADuplicate() {
        let first = call(1)
        let again = call(2)
        let otherQuery = call(3, "\(Self.rates)?base=EUR")
        let posts = [call(4, method: "POST"), call(5, method: "POST")]

        let marks = HTTPCallMarks([first, again, otherQuery] + posts)

        #expect(marks.marks(of: first) == [.duplicate])
        #expect(marks.marks(of: again) == [.duplicate])
        #expect(marks.marks(of: otherQuery).isEmpty)
        #expect(posts.allSatisfy { post in marks.marks(of: post).isEmpty })
    }

    @Test func twoCallsWithAnotherHiddenSecretAreNoDuplicate() {
        let calls = [("a1", 1), ("b2", 2), ("a1", 3)].map { mark, seq in
            CaughtDump(requestID: "a1", seq: seq, time: Date(timeIntervalSince1970: 0), kind: .http, label: "GET", text: "\(Self.rates)?token=<hidden>", detail: "200", ref: mark)
        }

        #expect(calls.map { call in HTTPCallMarks(calls).marks(of: call) } == [[.duplicate], [], [.duplicate]])
        #expect(rows(of: calls).map { row in row.entries.map(\.seq) } == [[1, 3], [2]])
    }

    @Test func entriesOfOtherKindsHaveNoMarks() {
        let query = CaughtDump(requestID: "a1", seq: 1, time: Date(timeIntervalSince1970: 0), kind: .query, label: "GET", text: Self.rates, milliseconds: 5000, detail: "500")

        let marks = HTTPCallMarks([query, call(2)])

        #expect(marks.entries.isEmpty)
    }

    @Test func theDuplicateCallsShowAsOneRowAtTheirFirstPlaceWithTheTotalTime() {
        let payment = call(2, method: "POST", "https://payments.example/v2/payments", milliseconds: 312.5, detail: "422")
        let calls = [call(1, milliseconds: 90), payment, call(3, milliseconds: 60.5), call(4, "https://api.example/slow", milliseconds: 1400)]

        let rows = rows(of: calls)

        #expect(rows.map { row in row.entries.map(\.seq) } == [[1, 3], [2], [4]])
        #expect(rows.map(\.milliseconds) == [150.5, 312.5, 1400])
        #expect(rows.map { row in row.tags.map(\.text) } == [["duplicate · 2×"], ["failed"], ["slow"]])
        #expect(rows.map { row in row.tags.map(\.tone) } == [[.warning], [.error], [.error]])
        #expect(rows.map(\.status) == [.answer(200), .answer(422), .answer(200)])
    }

    @Test func aRowOfDuplicatesShowsTheStatusOfItsFirstFailedCallAndAllItsTags() throws {
        let row = try #require(rows(of: [call(1), call(2, milliseconds: 1200, detail: "503"), call(3, detail: "404")]).first)

        #expect(row.entries.count == 3)
        #expect(row.status == .answer(503))
        #expect(row.tags.map(\.text) == ["failed", "duplicate · 3×", "slow"])
        #expect(row.marks == [.failed, .duplicate, .slow])
    }

    @Test func aRowWithoutATimeHasNoTime() {
        let rows = rows(of: [call(1, method: "POST", milliseconds: nil, detail: "not awaited"), call(2, milliseconds: nil), call(3, milliseconds: 40)])

        #expect(rows.map(\.milliseconds) == [nil, 40])
        #expect(rows[0].tags.isEmpty)
        #expect(rows[0].status == .notAwaited)
    }

    @Test func eachEntryThatIsNoCallIsLeftOutOfTheRows() {
        let log = CaughtDump(requestID: "a1", seq: 9, time: Date(timeIntervalSince1970: 0), kind: .log, label: "info", text: Self.rates)

        #expect(rows(of: [log, call(1)]).map { row in row.entries.map(\.seq) } == [[1]])
    }
}
