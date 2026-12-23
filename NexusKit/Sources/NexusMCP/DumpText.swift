import Foundation
import NexusCore
import NexusIPC

// The text of the caught entries for nexus dumps and the MCP tool read_dumps.

// One entry of any kind with its request, as one JSON line. The key stays dump, as in the first
// version. Dates are ISO 8601. tree is the JSON of the tree as one string, as PHP sent it. For an
// HTTP call it is the JSON of its headers and bodies (HTTPCallData). The numbers of the store are
// values for the app. So the line leaves them out: a number of 0 has no key. marks holds the marks
// of a query or an HTTP call and has no key for the other entries.
public struct CaughtDumpLine: Encodable, Sendable {
    public let request: DumpedRequest
    public let dump: CaughtDump
    public let marks: [String]?

    public init(request: DumpedRequest, dump: CaughtDump, marks: [String] = []) {
        var plainRequest = request
        plainRequest.lastNumber = 0
        plainRequest.firstNumber = 0
        var plainDump = dump
        plainDump.number = 0

        self.request = plainRequest
        self.dump = plainDump
        self.marks = marks.isEmpty ? nil : marks
    }
}

// The tags of each query and each HTTP call for nexus dumps and read_dumps. The text shows each
// query on its own line. So each query gets the tag of its group as the app shows it: "N+1 · 12×" or
// "duplicate · 2×". The groups come from QueryRow.rows. So a query that is N+1 and duplicate is only
// in its N+1 group. A single query with a copy in an N+1 group gets "duplicate", and a slow query
// gets "slow", as in the app. A call gets the tags of HTTPCallTag in the same way. The groups need
// all queries and all calls of the request.
public struct EntryTags: Sendable {
    private struct Group: Sendable {
        let kind: QueryRowKind
        let count: Int
        let isFirst: Bool
    }

    // The kinds of entries that have tags.
    public static let kinds: Set<CaughtDump.Kind> = [.query, .http]

    private let queryMarks: QueryMarks
    private let callMarks: HTTPCallMarks
    private let groups: [String: Group]
    private let callCounts: [String: Int]

    public init(_ entries: some Sequence<CaughtDump>) {
        let queries = entries.filter { entry in entry.kind == .query }
        let calls = entries.filter { entry in entry.kind == .http }
        let queryMarks = QueryMarks(queries)
        let callMarks = HTTPCallMarks(calls)
        var groups: [String: Group] = [:]
        var callCounts: [String: Int] = [:]

        for row in QueryRow.rows(of: queries, marks: queryMarks, query: { query in query }) {
            for (index, query) in row.entries.enumerated() {
                groups[query.id] = Group(kind: row.kind, count: row.entries.count, isFirst: index == 0)
            }
        }

        for row in HTTPCallRow.rows(of: calls, marks: callMarks, call: { call in call }) {
            for call in row.entries {
                callCounts[call.id] = row.entries.count
            }
        }

        self.queryMarks = queryMarks
        self.callMarks = callMarks
        self.groups = groups
        self.callCounts = callCounts
    }

    // The marks for the JSON line, for example "n_plus_one" or "failed".
    public func markNames(of entry: CaughtDump) -> [String] {
        queryMarks.marks(of: entry).sorted().map(\.rawValue) + callMarks.marks(of: entry).sorted().map(\.rawValue)
    }

    public func texts(of entry: CaughtDump) -> [String] {
        guard entry.kind == .http else {
            return queryTexts(of: entry)
        }

        return HTTPCallTag.tags(of: callMarks.marks(of: entry), count: callCounts[entry.id] ?? 1).map(\.text)
    }

    private func queryTexts(of query: CaughtDump) -> [String] {
        let marks = queryMarks.marks(of: query)
        let group = groups[query.id]
        var texts: [String] = []

        if let group, let tag = DumpEntryText.groupTag(group.kind, count: group.count) {
            texts.append(tag)
        } else if marks.contains(.duplicate) {
            texts.append("duplicate")
        }

        if marks.contains(.slow) {
            texts.append("slow")
        }

        return texts
    }

    // The note of the app follows the first query of each N+1 group. Only Laravel sends a pattern.
    // So a query with a pattern comes from a Laravel site.
    public func note(after query: CaughtDump) -> String? {
        guard let group = groups[query.id], group.kind == .nPlusOne, group.isFirst else {
            return nil
        }

        return DumpEntryText.nPlusOneNote(count: group.count, isLaravel: query.pattern != nil)
    }
}

// The time of a request. A request of an earlier day shows its date too, because the list keeps
// the dumps of earlier runs. The formats are made once.
public struct DumpTimeText: Sendable {
    private let calendar: Calendar
    private let time: Date.VerbatimFormatStyle
    private let dateAndTime: Date.VerbatimFormatStyle

    public init(timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar

        time = Date.VerbatimFormatStyle(format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)", timeZone: timeZone, calendar: calendar)
        dateAndTime = Date.VerbatimFormatStyle(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)", timeZone: timeZone, calendar: calendar)
    }

    public func text(_ date: Date, now: Date) -> String {
        calendar.isDate(date, inSameDayAs: now) ? date.formatted(time) : date.formatted(dateAndTime)
    }
}

// The texts of the app come from NexusCore. So the CLI, the MCP tool, the app and the web page name
// a request and its entries the same way. locale is for the tests.
public enum DumpText {
    // A failed job shows its try as its status: "try 3 of 3".
    public static func header(of request: DumpedRequest, now: Date, times: DumpTimeText) -> String {
        var parts = [times.text(request.started, now: now), request.displayMethod, request.title]
        parts += [request.statusText, request.durationText].compactMap { $0 }

        // The URL of a web request names its host already.
        if request.kind != .http, let site = request.site {
            parts.append(request.workspace.map { "workspace \($0) of \(site)" } ?? site)
        }

        return parts.joined(separator: "  ")
    }

    // How much of an HTTP call shows under its line. failure shows the start of the answer of a failed
    // call, or its error. full shows the headers and the bodies of each call, each body up to
    // bodyLimit characters.
    public enum CallDetail: Sendable, Equatable {
        case failure
        case full(bodyLimit: Int = .max)
    }

    // The entries of one request with the headers and the bodies of its calls. The bodies share the
    // room that the other lines leave. So a large answer never pushes a later query out of the text.
    public static func fullLines(of entries: [CaughtDump], tags: EntryTags, room: Int, locale: Locale = .current) -> [String] {
        let lines = { (limit: Int) in entries.flatMap { entry in Self.lines(of: entry, tags: tags, callDetail: .full(bodyLimit: limit), locale: locale) } }
        let bodies = entries.compactMap { entry in entry.decodedCall() }.flatMap { data in [data.requestBody, data.body] }
        let sizes = bodies.compactMap { body in body.map { body in bodyText(body).count } }

        guard !sizes.isEmpty else {
            return lines(.max)
        }

        // Each body also adds the line break after it.
        let withoutBodies = lines(0).reduce(sizes.count) { size, line in size + line.count + 1 }
        return lines(sharedLimit(of: sizes, room: max(room - withoutBodies, 0)))
    }

    // The highest limit with which all texts fit in the room. A text below the limit leaves its room
    // to the larger texts.
    static func sharedLimit(of sizes: [Int], room: Int) -> Int {
        var room = room
        let sorted = sizes.sorted()

        for (index, size) in sorted.enumerated() {
            let share = room / (sorted.count - index)

            guard size <= share else {
                return share
            }

            room -= size
        }

        return .max
    }

    // The number of characters of a failed answer that show without its request.
    static let failedAnswerLimit = 2000

    // The lines under the line of a request: the job of a worker, the counts, and the queries and the
    // HTTP calls that PHP did not keep. A request with only dumps gets no counts. So its text stays as
    // before. id starts the counts with the id of the request, for read_dumps.
    public static func details(of request: DumpedRequest, id: Bool = false, locale: Locale = .current) -> [String] {
        var lines = request.job.map(jobLines(of:)) ?? []
        var counts = [Count.text(request.dumpCount, "dump")]

        if request.queryCount > 0 {
            counts.append("\(Count.text(request.queryCount, "query", plural: "queries")) in \(DumpEntryText.milliseconds(request.queryMilliseconds, locale: locale))")
        }

        if request.httpCount > 0 {
            counts.append("\(Count.text(request.httpCount, "HTTP call")) in \(DumpEntryText.milliseconds(request.httpMilliseconds, locale: locale))")
        }

        if request.logCount > 0 {
            counts.append(Count.text(request.logCount, "log line"))
        }

        if request.jobCount > 0 {
            counts.append(Count.text(request.jobCount, "job"))
        }

        if request.marks.contains(.nPlusOne) {
            counts.append("N+1")
        }

        if request.dumpCount == 0 {
            counts.removeFirst()
        }

        if id {
            counts.insert("request \(request.id)", at: 0)
        }

        if id || request.entryCount > request.dumpCount {
            lines.append("  \(counts.joined(separator: " · "))")
        }

        if request.droppedQueries > 0 {
            lines.append("  \(DumpEntryText.droppedQueries(request.droppedQueries))")
        }

        if request.droppedCalls > 0 {
            lines.append("  \(DumpEntryText.droppedCalls(request.droppedCalls))")
        }

        return lines
    }

    // The header shows the try of a failed job. The app shows no try of a job that ended well.
    private static func jobLines(of job: JobRun) -> [String] {
        var lines: [String] = []

        if let queue = DumpEntryText.queue(of: job) {
            lines.append("  Queue   \(queue)")
        }

        if let command = job.command {
            lines.append("  Worker  \(command)")
        }

        if let queuedBy = job.queuedBy {
            lines.append("  From    request \(queuedBy)")
        }

        return lines
    }

    // tags holds the tags of all queries and all HTTP calls of the request. Each entry starts with
    // its kind.
    public static func lines(of entry: CaughtDump, tags: EntryTags, callDetail: CallDetail = .failure, locale: Locale = .current) -> [String] {
        switch entry.kind {
        case .dump, .dd: dumpLines(of: entry)
        case .query: queryLines(of: entry, tags: tags, locale: locale)
        case .log: logLines(of: entry)
        case .job: jobLines(of: entry, locale: locale)
        case .http: callLines(of: entry, tags: tags, detail: callDetail, locale: locale)
        }
    }

    private static func dumpLines(of dump: CaughtDump) -> [String] {
        let label = dump.label.map { " \"\($0)\"" } ?? ""
        var lines = ["  \(dump.kind.rawValue)\(label)\(source(of: dump).map { " \($0)" } ?? "")"]
        lines += indented(withoutLastLineBreaks(dump.text))

        if dump.truncated {
            lines.append("    [The text stops here, because the dump is larger than 64 KB.]")
        }

        return lines
    }

    // The line joins the lines of the SQL. The JSON keeps the exact text.
    private static func queryLines(of query: CaughtDump, tags: EntryTags, locale: Locale) -> [String] {
        let sql = query.text.replacing(/\s*\n\s*/, with: " ").trimmingCharacters(in: .whitespaces)
        var parts = ["query"]
        parts += [query.milliseconds.map { milliseconds in DumpEntryText.milliseconds(milliseconds, locale: locale) }].compactMap { $0 }
        parts += tags.texts(of: query)
        parts.append(sql)
        parts += [source(of: query)].compactMap { $0 }

        var lines = ["  \(parts.joined(separator: "  "))"]

        if query.truncated {
            lines.append("    [The SQL stops here, because it is larger than 64 KB.]")
        }

        if let note = tags.note(after: query) {
            lines.append("    \(note)")
        }

        return lines
    }

    // The first line of the message stays on the line of the entry. The other lines and the context
    // follow with an indent.
    private static func logLines(of log: CaughtDump) -> [String] {
        let message = withoutLastLineBreaks(log.text).split(separator: "\n", omittingEmptySubsequences: false)
        let level = (log.label ?? "log") + (log.detail.map { " (\($0))" } ?? "")
        var parts = ["log", level, String(message.first ?? "")]
        parts += [source(of: log)].compactMap { $0 }

        var lines = ["  \(parts.joined(separator: "  "))"]
        lines += indented(message.dropFirst().joined(separator: "\n"))

        if log.truncated {
            lines.append("    [The message stops here, because it is larger than 64 KB.]")
        }

        if let context = log.decodedTree() {
            lines += indented(DumpEntryText.text(of: context))
        }

        return lines
    }

    private static func jobLines(of row: CaughtDump, locale: Locale) -> [String] {
        let time = row.milliseconds.map { milliseconds in DumpEntryText.milliseconds(milliseconds, locale: locale) }
        var parts = ["job", row.label ?? "queued", row.text]
        parts += [time, row.detail, source(of: row)].compactMap { $0 }
        return ["  \(parts.joined(separator: "  "))"]
    }

    // One line for the call, then its detail. In the short form only a failed call has a detail. So
    // the bodies of the other calls do not decode.
    private static func callLines(of call: CaughtDump, tags: EntryTags, detail: CallDetail, locale: Locale) -> [String] {
        let time = call.milliseconds.map { milliseconds in DumpEntryText.milliseconds(milliseconds, locale: locale) }
        let address = [call.label, call.text].compactMap { $0 }.joined(separator: " ")
        var parts = ["http"]
        parts += [time].compactMap { $0 }
        parts += tags.texts(of: call)
        parts.append(address)
        parts += [call.detail, source(of: call)].compactMap { $0 }

        var lines = ["  \(parts.joined(separator: "  "))"]

        if call.truncated {
            lines.append("    [\(HTTPCallText.shortenedAddress)]")
        }

        switch detail {
        case .failure: return lines + failureLines(of: call, locale: locale)
        case .full(let bodyLimit): return lines + fullCallLines(of: call, bodyLimit: bodyLimit, locale: locale)
        }
    }

    // The start of the answer of a failed call. Without a body the error or the note shows, so the
    // reader knows why there is no text.
    private static func failureLines(of call: CaughtDump, locale: Locale) -> [String] {
        let status = HTTPCallStatus(call.detail)

        guard status.isFailed, let data = call.decodedCall() else {
            return []
        }

        let texts = [data.body, data.error].compactMap { $0 }

        guard let text = texts.first(where: { text in !text.isEmpty }) else {
            let note = HTTPCallText.hasAnswer(status: status) ? HTTPCallText.answerNote(data, locale: locale) : nil
            return note.map { note in ["    [\(note)]"] } ?? []
        }

        let start = text.prefix(failedAnswerLimit)
        let lines = indented(withoutLastLineBreaks(String(start)))
        return start.endIndex == text.endIndex ? lines : lines + ["    [The text stops here after 2,000 characters.]"]
    }

    private static func fullCallLines(of call: CaughtDump, bodyLimit: Int, locale: Locale) -> [String] {
        let status = HTTPCallStatus(call.detail)

        guard let data = call.decodedCall() else {
            return ["    [\(HTTPCallText.noDetail)]"]
        }

        var lines: [String] = []

        if !data.requestHeaders.isEmpty {
            lines.append("    \(HTTPCallText.requestHeadersTitle)")
            lines += data.requestHeaders.map { header in "      \(header.name): \(header.shownValue)" }
        }

        lines += bodyLines(title: HTTPCallText.dataTitle, body: data.requestBody, limit: bodyLimit, note: HTTPCallText.dataNote(data, locale: locale))

        let answer = HTTPCallText.answerLines(status: status, data: data, locale: locale).map(\.value)
        lines.append(answer.isEmpty ? "    \(HTTPCallText.answerTitle)" : "    \(HTTPCallText.answerTitle)  \(answer.joined(separator: " · "))")

        if status == .notAwaited {
            lines.append("      [\(HTTPCallText.notAwaited)]")
        }

        if HTTPCallText.hasAnswer(status: status) {
            lines += bodyLines(title: HTTPCallText.answerDataTitle, body: data.body, limit: bodyLimit, note: HTTPCallText.answerNote(data, locale: locale))
        }

        return lines
    }

    private static func bodyLines(title: String, body: String?, limit: Int, note: String?) -> [String] {
        let text = bodyText(body ?? "")
        let start = text.prefix(limit)
        var lines = ["    \(title)"]

        if !start.isEmpty {
            lines += start.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }

        if start.endIndex != text.endIndex {
            lines.append("      [The text of this body stops here, because the text of the request is too long. nexus dumps --json gives the whole body.]")
        }

        lines += [note].compactMap { $0 }.map { note in "      [\(note)]" }
        return lines
    }

    private static func bodyText(_ body: String) -> String {
        indented(LinkRequestText.shownBody(body), by: 6).joined(separator: "\n")
    }

    private static func source(of entry: CaughtDump) -> String? {
        entry.file.map { file in "at \(file)\(entry.line.map { ":\($0)" } ?? "")" }
    }

    private static func withoutLastLineBreaks(_ text: String) -> Substring {
        var text = Substring(text)

        while text.hasSuffix("\n") {
            text = text.dropLast()
        }

        return text
    }

    private static func indented(_ text: some StringProtocol, by spaces: Int = 4) -> [String] {
        guard !text.isEmpty else {
            return []
        }

        let indent = String(repeating: " ", count: spaces)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "\(indent)\($0)" }
    }

    public static func json(request: DumpedRequest, dump: CaughtDump, marks: [String] = []) throws -> String {
        String(decoding: try JSONEncoder.mcp.encode(CaughtDumpLine(request: request, dump: dump, marks: marks)), as: UTF8.self)
    }

    // The blocks of an event list hold all places. place keeps only the blocks of one site or
    // workspace. nil keeps all.
    public static func notes(of state: DumpState, place: DumpPlace?) -> [String] {
        var notes: [String] = []

        if !state.settings.catchDumps {
            notes.append("Catch dumps is off. So Nexus catches no new dumps. Turn it on with: nexus dumps settings --catch-dumps on")
        }

        notes += (state.problem ?? "").split(separator: "\n").map { "Warning: \($0)" }
        notes += state.blocked
            .filter { block in block.isShown(for: state.settings) && place.includes(block.place ?? DumpPlace()) }
            .map { block in "Warning: \(block.title). \(block.message)" }
        return notes
    }

    public static func noRequests(of host: String?) -> String {
        host.map { "Nexus has no requests of \($0)." } ?? "Nexus has no requests."
    }

    public static func lines(of settings: DumpSettings) -> [String] {
        [
            "Catch dumps       \(onOff(settings.catchDumps))",
            "Catch queries     \(onOff(settings.catchQueries))",
            "Catch HTTP calls  \(onOff(settings.catchHTTP))",
            "Catch log lines   \(onOff(settings.catchLogs))",
            "Catch queue jobs  \(onOff(settings.catchJobs))",
            "Page              \(settings.pageMode.rawValue) (\(settings.pageMode.title))",
            "Commands          \(onOff(settings.commands))",
        ]
    }

    private static func onOff(_ value: Bool) -> String {
        value ? "on" : "off"
    }
}
