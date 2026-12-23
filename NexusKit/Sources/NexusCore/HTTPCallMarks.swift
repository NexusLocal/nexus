import Foundation

// The status of an HTTP call, as PHP sends it in detail (section 7 of docs/plan-http-calls.md).
public enum HTTPCallStatus: Sendable, Equatable {
    public static let noAnswerText = "no answer"
    public static let notAwaitedText = "not awaited"

    case answer(Int)
    // The connection failed.
    case noAnswer
    // WordPress sent the call with blocking false. So the site did not wait for the answer.
    case notAwaited
    // A detail of a newer PHP side, or none.
    case unknown(String?)

    public init(_ detail: String?) {
        switch detail {
        case Self.noAnswerText: self = .noAnswer
        case Self.notAwaitedText: self = .notAwaited
        default: self = detail.flatMap(Int.init).map(HTTPCallStatus.answer) ?? .unknown(detail)
        }
    }

    // "422", "no answer" or "not awaited".
    public var text: String? {
        switch self {
        case .answer(let status): String(status)
        case .noAnswer: Self.noAnswerText
        case .notAwaited: Self.notAwaitedText
        case .unknown(let detail): detail
        }
    }

    public var isFailed: Bool {
        switch self {
        case .answer(let status): status >= 400
        case .noAnswer: true
        case .notAwaited, .unknown: false
        }
    }

    public var tone: HTTPStatusTone {
        switch self {
        case .answer(200...299): .success
        case .answer(400...499): .warning
        case .answer(500...): .error
        case .noAnswer: .error
        case .answer, .notAwaited, .unknown: .neutral
        }
    }
}

// The color of the status of an HTTP call: green, orange, red or gray.
public enum HTTPStatusTone: String, Sendable, CaseIterable {
    case success
    case warning
    case error
    case neutral
}

public enum HTTPCallMark: String, Codable, Sendable, CaseIterable, Comparable {
    case failed
    case duplicate
    case slow

    public static func < (lhs: HTTPCallMark, rhs: HTTPCallMark) -> Bool {
        (allCases.firstIndex(of: lhs) ?? 0) < (allCases.firstIndex(of: rhs) ?? 0)
    }
}

// The marks of the HTTP calls of one request, as QueryMarks gives them for the queries. The app, the
// web page, nexus dumps and read_dumps use the same marks.
// - failed: the status is 400 or higher, or the connection failed.
// - duplicate: the request called the same address with GET two times or more.
// - slow: the call took 1 s or more. A call goes over the internet. So its limit is higher than the
//   limit of a query.
public struct HTTPCallMarks: Sendable, Equatable {
    public static let slowMilliseconds = 1000.0
    public static let duplicateCount = 2

    // By the id of the entry. An entry without marks has no key.
    public let entries: [String: Set<HTTPCallMark>]

    // Give the entries of one request. Each entry that is not an HTTP call has no marks.
    public init(_ entries: some Sequence<CaughtDump>) {
        let calls = entries.filter { entry in entry.kind == .http }
        var addressCounts: [CalledAddress: Int] = [:]

        for call in calls where Self.isRead(call) {
            addressCounts[CalledAddress(call), default: 0] += 1
        }

        var marked: [String: Set<HTTPCallMark>] = [:]

        for call in calls {
            var marks: Set<HTTPCallMark> = []

            if HTTPCallStatus(call.detail).isFailed {
                marks.insert(.failed)
            }

            if Self.isRead(call), addressCounts[CalledAddress(call)] ?? 0 >= Self.duplicateCount {
                marks.insert(.duplicate)
            }

            if Self.isSlow(call.milliseconds) {
                marks.insert(.slow)
            }

            if !marks.isEmpty {
                marked[call.id] = marks
            }
        }

        self.entries = marked
    }

    public func marks(of entry: CaughtDump) -> Set<HTTPCallMark> {
        entries[entry.id] ?? []
    }

    public static func isSlow(_ milliseconds: Double?) -> Bool {
        milliseconds ?? 0 >= slowMilliseconds
    }

    // Only a GET reads the same data again. Two times the same POST can be correct.
    private static func isRead(_ call: CaughtDump) -> Bool {
        call.label == "GET"
    }
}

// Two addresses with another secret show the same text. PHP then gives each of them its own mark in
// ref. So they are no duplicate.
private struct CalledAddress: Hashable {
    let text: String
    let mark: String?

    init(_ call: CaughtDump) {
        text = call.text
        mark = call.ref
    }
}

// A tag of a row: "failed", "duplicate · 2×" or "slow".
public struct HTTPCallTag: Sendable, Equatable {
    public let text: String
    public let tone: DumpTagTone

    public init(text: String, tone: DumpTagTone) {
        self.text = text
        self.tone = tone
    }

    // count is the number of calls with the same address.
    public static func tags(of marks: Set<HTTPCallMark>, count: Int) -> [HTTPCallTag] {
        marks.sorted().map { mark in
            switch mark {
            case .failed: HTTPCallTag(text: "failed", tone: .error)
            case .duplicate: HTTPCallTag(text: "duplicate · \(count)×", tone: .warning)
            case .slow: HTTPCallTag(text: "slow", tone: .error)
            }
        }
    }
}

// A row of the HTTP calls tab. The calls with the mark duplicate for one address show as one row, at
// the place of the first of them. Entry is the type of the caller for a call, for example the shown
// dump of the app.
public struct HTTPCallRow<Entry> {
    public let entries: [Entry]
    // The marks of all calls of the row together.
    public let marks: Set<HTTPCallMark>
    // The status of the first failed call, or else of the first call.
    public let status: HTTPCallStatus
    // The time of all calls of the row together. nil when no call of the row has a time.
    public let milliseconds: Double?

    public var tags: [HTTPCallTag] {
        HTTPCallTag.tags(of: marks, count: entries.count)
    }

    // Each entry that is not an HTTP call is left out.
    public static func rows(of entries: [Entry], marks: HTTPCallMarks, call: (Entry) -> CaughtDump) -> [HTTPCallRow] {
        var rows: [[Entry]] = []
        var rowOfAddress: [CalledAddress: Int] = [:]

        for entry in entries {
            let caught = call(entry)

            guard caught.kind == .http else {
                continue
            }

            guard marks.marks(of: caught).contains(.duplicate) else {
                rows.append([entry])
                continue
            }

            if let index = rowOfAddress[CalledAddress(caught)] {
                rows[index].append(entry)
                continue
            }

            rowOfAddress[CalledAddress(caught)] = rows.count
            rows.append([entry])
        }

        return rows.map { row in
            let calls = row.map(call)
            let statuses = calls.map { call in HTTPCallStatus(call.detail) }
            let times = calls.compactMap(\.milliseconds)

            return HTTPCallRow(
                entries: row,
                marks: calls.reduce(into: []) { all, call in all.formUnion(marks.marks(of: call)) },
                status: statuses.first(where: \.isFailed) ?? statuses[0],
                milliseconds: times.isEmpty ? nil : times.reduce(0, +)
            )
        }
    }
}

extension HTTPCallRow: Sendable where Entry: Sendable {}
