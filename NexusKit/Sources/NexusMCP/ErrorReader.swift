import Foundation
import NexusCore

// An earlier exception in the chain of an error. The cause of an error is often in the last one
// (issue #20). at is the file and the line.
public struct PreviousException: Codable, Sendable, Equatable {
    public let exceptionClass: String
    public let message: String
    public let at: String?
    public let trace: [String]?

    private enum CodingKeys: String, CodingKey {
        case exceptionClass = "class"
        case message, at, trace
    }
}

// The web request of an error (issue #20). The access log gives the method, the path and the
// status. The hooks of the dump viewer give the full URL and the route.
public struct ErrorRequest: Codable, Sendable, Equatable {
    public var method: String
    public var path: String
    public var status: Int?
    public var url: String?
    public var route: String?
}

// exceptionClass and at are the class and the place of the first exception. exceptionMessage is
// its message when the log line has another text. previous holds the rest of its chain. context
// holds the context and the extra data of the log record, for example the data of Laravel
// Context. request, command and job tell what ran (issue #20).
public struct SiteError: Codable, Sendable, Equatable {
    public let source: String
    public let time: String?
    public let level: String?
    public let message: String
    public let trace: [String]?
    public let file: String
    public var exceptionClass: String?
    public var exceptionMessage: String?
    public var at: String?
    public var previous: [PreviousException]?
    public var context: [String: JSONValue]?
    public var request: ErrorRequest?
    public var command: String?
    public var job: String?

    let date: Date?
    // What the frames of the error say about its start: a web request, a command or a job.
    var origin: ErrorOrigin?

    private enum CodingKeys: String, CodingKey {
        case source, time, level, message, trace, file, exceptionMessage, at, previous, context, request, command, job
        case exceptionClass = "class"
    }

    init(source: String, time: String?, level: String? = nil, message: String, trace: [String]? = nil, file: URL, date: Date?) {
        self.source = source
        self.time = time
        self.level = level
        self.message = message
        self.trace = trace
        self.file = file.path(percentEncoded: false)
        self.date = date
    }

    // The agent fixes the code of the project. So a frame in vendor/ seldom helps it. Short paths
    // and fewer frames also keep the result small.
    func relative(to project: String) -> SiteError {
        let prefixes = ErrorReader.folderPrefixes(of: project)

        func shortened(_ text: String) -> String {
            prefixes.reduce(text) { $0.replacing($1, with: "") }
        }

        func shortFrames(_ frames: [String]) -> [String] {
            let kept = frames.enumerated()
                .filter { $0.offset == 0 || !$0.element.contains("/vendor/") }
                .prefix(ErrorReader.frames)
                .map { String(shortened($0.element).prefix(ErrorReader.frameLength)) }
            let left = frames.count - kept.count
            return left > 0 ? kept + ["\(left) more frames left out, most of them in vendor/"] : kept
        }

        var short = SiteError(source: source, time: time, level: level, message: shortened(message), trace: trace.map(shortFrames), file: URL(filePath: file), date: date)
        short.exceptionClass = exceptionClass
        short.exceptionMessage = exceptionMessage.map(shortened)
        short.at = at.map(shortened)
        short.previous = previous?.map { PreviousException(exceptionClass: $0.exceptionClass, message: shortened($0.message), at: $0.at.map(shortened), trace: $0.trace.map(shortFrames)) }
        short.context = context
        short.request = request
        short.command = command.map(shortened)
        short.job = job
        short.origin = origin
        return short
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(String.self, forKey: .source)
        time = try container.decodeIfPresent(String.self, forKey: .time)
        level = try container.decodeIfPresent(String.self, forKey: .level)
        message = try container.decode(String.self, forKey: .message)
        trace = try container.decodeIfPresent([String].self, forKey: .trace)
        file = try container.decode(String.self, forKey: .file)
        exceptionClass = try container.decodeIfPresent(String.self, forKey: .exceptionClass)
        exceptionMessage = try container.decodeIfPresent(String.self, forKey: .exceptionMessage)
        at = try container.decodeIfPresent(String.self, forKey: .at)
        previous = try container.decodeIfPresent([PreviousException].self, forKey: .previous)
        context = try container.decodeIfPresent([String: JSONValue].self, forKey: .context)
        request = try container.decodeIfPresent(ErrorRequest.self, forKey: .request)
        command = try container.decodeIfPresent(String.self, forKey: .command)
        job = try container.decodeIfPresent(String.self, forKey: .job)
        date = nil
    }
}

enum ErrorOrigin: Sendable, Equatable {
    case web
    case command
    case job
}

// An error line of Laravel that the hooks of the dump viewer caught, with what ran (issue #20).
// target is the path of a web request, the line of a command or the name of a job.
public struct CaughtLogLine: Sendable, Equatable {
    public let date: Date
    public let text: String
    public let kind: DumpedRequest.Kind
    public let method: String?
    public let url: String?
    public let target: String
    public let route: String?

    public init(date: Date, text: String, kind: DumpedRequest.Kind, method: String? = nil, url: String? = nil, target: String, route: String? = nil) {
        self.date = date
        self.text = text
        self.kind = kind
        self.method = method
        self.url = url
        self.target = target
        self.route = route
    }
}

// Each reader reads only the end of a log, because a log can be large. A message and a frame stop
// at a length that keeps the result below the warning size of Claude Code.
public enum ErrorReader {
    public static let tailBytes = 512 * 1024
    static let messageLength = 1500
    static let frameLength = 300
    static let frames = 12

    public struct Sources: Sendable {
        public let laravelLogs: URL?
        public let wordPressLog: URL?
        public let phpLog: URL?
        public let siteFolder: String
        // The worktrees of the workspaces in the project folder, such as .claude/worktrees/fix.
        // Their PHP errors belong to the workspace and not to the site.
        public let otherFolders: [String]
        public let accessLogs: [URL]
        public let appLog: URL?
        public let timeZone: TimeZone

        public init(laravelLogs: URL?, wordPressLog: URL?, phpLog: URL?, siteFolder: String, otherFolders: [String] = [], accessLogs: [URL], appLog: URL?, timeZone: TimeZone) {
            self.laravelLogs = laravelLogs
            self.wordPressLog = wordPressLog
            self.phpLog = phpLog
            self.siteFolder = siteFolder
            self.otherFolders = otherFolders
            self.accessLogs = accessLogs
            self.appLog = appLog
            self.timeZone = timeZone
        }
    }

    static func folderPrefixes(of folder: String) -> [String] {
        LogFolders.prefixes(of: folder)
    }

    // The newest errors of the Laravel log, with their full paths. last_errors reads them first,
    // because their times tell which caught requests it must read.
    public static func laravelErrors(in sources: Sources, limit: Int) -> [SiteError] {
        sources.laravelLogs.map { folder in laravelErrors(in: folder, timeZone: sources.timeZone, limit: limit) } ?? []
    }

    // laravel holds the errors of laravelErrors(in:limit:). caught holds the error lines of Laravel
    // that the hooks of the dump viewer caught, with what ran.
    public static func errors(in sources: Sources, laravel: [SiteError], caught: [CaughtLogLine] = [], limit: Int) -> [SiteError] {
        var all = laravel

        if let file = sources.wordPressLog {
            all += wordPressErrors(in: file, limit: limit)
        }

        if let file = sources.phpLog {
            all += phpErrors(in: file, siteFolder: sources.siteFolder, otherFolders: sources.otherFolders, limit: limit)
        }

        for file in sources.accessLogs {
            all += failedRequests(in: file, limit: limit)
        }

        if let file = sources.appLog {
            all += nodeErrors(in: file, limit: limit)
        }

        let newest = withRequests(withCaught(all, lines: caught)).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.prefix(limit)
        return newest.map { $0.relative(to: sources.siteFolder) }
    }

    // storage/logs/laravel.log and the daily files such as laravel-2026-11-10.log, newest file
    // first. An entry starts with [2026-11-10 11:00:00] local.ERROR: and its stack trace follows
    // on the next lines.
    static func laravelErrors(in folder: URL, timeZone: TimeZone, limit: Int) -> [SiteError] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "log" }
            .sorted { modified($0) > modified($1) }
            .prefix(3)
        var errors: [SiteError] = []

        for file in files where errors.count < limit {
            errors += laravelErrors(text: tail(of: file), file: file, timeZone: timeZone, limit: limit - errors.count).reversed()
        }

        return errors
    }

    // The errors of a log text, oldest first. Only the newest limit entries get their detail. A
    // log full of errors has many entries. The detail of an entry costs much more than its start.
    static func laravelErrors(text: String, file: URL, timeZone: TimeZone, limit: Int = .max) -> [SiteError] {
        let start = #/^\[(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})[^\]]*\] [\w-]+\.(\w+):\s/#
        let serious: Set<String> = ["ERROR", "CRITICAL", "ALERT", "EMERGENCY"]
        var entries: [(time: String, level: String, first: Substring, raw: [Substring])] = []
        var current: (time: String, level: String, lines: [Substring], raw: [Substring])?
        let dates = formatter("yyyy-MM-dd HH:mm:ss", timeZone: timeZone)

        func close() {
            guard let entry = current, serious.contains(entry.level.uppercased()), let first = entry.lines.first else {
                return
            }

            entries.append((entry.time, entry.level.uppercased(), first, entry.raw))
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let match = line.firstMatch(of: start) {
                close()
                let rest = line[match.range.upperBound...]
                current = (String(match.output.1).replacing("T", with: " "), String(match.output.2), [line.prefix(upTo: match.range.lowerBound) + "\(match.output.2): " + rest], [line])
                continue
            }

            current?.lines.append(line)
            current?.raw.append(line)
        }

        close()

        return entries.suffix(limit).map { entry in
            let firstLine = String(entry.first.drop { $0 != ":" }.dropFirst().prefix(messageLength)).trimmingCharacters(in: .whitespaces)
            return laravelError(raw: entry.raw.joined(separator: "\n"), time: entry.time, level: entry.level, firstLine: firstLine, file: file, date: dates.date(from: entry.time))
        }
    }

    // raw is the entry as the log wrote it. The trace holds only the frames of the first exception.
    // Each earlier exception of the chain keeps its own class, message, place and frames (issue
    // #20). An entry that the parser cannot split keeps all its frames in the trace, as before.
    // The message is the first line of the text before the context. The context and the exception
    // have their own fields. firstLine is that line as the log wrote it, with the context. An
    // entry without a text before its context keeps it.
    static func laravelError(raw: String, time: String, level: String, firstLine: String, file: URL, date: Date?) -> SiteError {
        let detail = LogEntryParser.detail(of: raw, kind: .app, isCut: false)
        let traces = raw.components(separatedBy: "\n[previous exception] ").map { part in
            part.split(separator: "\n").filter { $0.hasPrefix("#") }.prefix(100).map { String($0.prefix(2000)) }
        }
        let isChain = !detail.exceptions.isEmpty && detail.exceptions.count == traces.count
        let trace = isChain ? traces[0] : traces.flatMap { $0 }
        let text = String(detail.message.prefix { !$0.isNewline }.prefix(messageLength)).trimmingCharacters(in: .whitespaces)
        var error = SiteError(source: "laravel", time: time, level: level, message: text.isEmpty ? firstLine : text, trace: trace.isEmpty ? nil : trace, file: file, date: date)
        let place = { (exception: LogException) in exception.file.map { "\($0):\(exception.line ?? 0)" } }

        error.exceptionClass = detail.exceptions.first?.className
        error.at = detail.exceptions.first.flatMap(place)

        if let own = detail.exceptions.first.map({ String($0.message.prefix(messageLength)).trimmingCharacters(in: .whitespacesAndNewlines) }), !own.isEmpty, own != error.message {
            error.exceptionMessage = own
        }

        error.context = detail.context.flatMap(context(of:))
        error.origin = origin(of: raw)

        if isChain, detail.exceptions.count > 1 {
            error.previous = zip(detail.exceptions.dropFirst(), traces.dropFirst()).map { exception, frames in
                PreviousException(exceptionClass: exception.className, message: String(exception.message.prefix(messageLength)), at: place(exception), trace: frames.isEmpty ? nil : frames)
            }
        }

        return error
    }

    // The frames of Laravel show what ran: a web request, the worker of a queue or the console. A
    // web request can run a job or a command itself. So the frames of a web request count first.
    // An error without these frames gives nil. The log writes each backslash of a class two times.
    static func origin(of raw: String) -> ErrorOrigin? {
        let text = raw.replacing("\\\\", with: "\\")

        if text.contains("Illuminate\\Foundation\\Http\\Kernel->") {
            return .web
        }

        if text.contains("Illuminate\\Queue\\Worker->") || text.contains("Illuminate\\Queue\\CallQueuedHandler->") {
            return .job
        }

        return text.contains("Illuminate\\Foundation\\Console\\Kernel->") || text.contains("Symfony\\Component\\Console\\Application->") ? .command : nil
    }

    static let contextKeys = 30
    static let contextDepth = 4
    static let contextTextLength = 500
    static let contextLength = 4000
    static let contextLeftOutKey = "values left out"

    // The context of a log record as JSON. The limits keep the result small for an agent. The
    // keys and the texts of the full context have about contextLength characters. A list or an
    // object that loses values says how many: a list in its last text, an object in the key
    // "values left out".
    static func context(of node: DumpNode) -> [String: JSONValue]? {
        var room = contextLength

        guard case .object(let values) = json(of: node, depth: 0, room: &room), !values.isEmpty else {
            return nil
        }

        return values
    }

    private static func json(of node: DumpNode, depth: Int, room: inout Int) -> JSONValue {
        let text = node.value ?? ""
        room -= (node.key?.count ?? 0) + min(text.count, contextTextLength)

        switch node.kind {
        case .null:
            return .null
        case .bool:
            return .bool(text == "true")
        case .int:
            return Int(text).map(JSONValue.int) ?? .string(text)
        case .float:
            return Double(text).map(JSONValue.double) ?? .string(text)
        case .array, .object:
            let children = node.children ?? []

            guard depth < contextDepth else {
                return .string("\(Count.text(children.count, "value")) left out")
            }

            var kept: [(key: String, value: JSONValue)] = []

            for child in children.prefix(contextKeys) where room > 0 {
                kept.append((child.key ?? "", json(of: child, depth: depth + 1, room: &room)))
            }

            let leftOut = children.count - kept.count

            guard children.contains(where: { $0.index != true }) || depth == 0 else {
                return .array(kept.map(\.value) + (leftOut > 0 ? [.string("\(Count.text(leftOut, "more value")) left out")] : []))
            }

            var object = Dictionary(kept.map { ($0.key, $0.value) }) { first, _ in first }

            if leftOut > 0 {
                object[contextLeftOutKey] = .int(leftOut)
            }

            return .object(object)
        default:
            return .string(String(text.prefix(contextTextLength)))
        }
    }

    // wp-content/debug.log: [10-Nov-2026 10:00:00 UTC] PHP Fatal error: ... Only the errors that
    // stop a page count. The errors of the database count too.
    static func wordPressErrors(in file: URL, limit: Int) -> [SiteError] {
        phpStyleErrors(text: tail(of: file), source: "wordpress", file: file, limit: limit) { _ in true }
    }

    // The PHP-FPM log of a PHP version holds the errors of all sites. Only the lines with the
    // folder of the site count.
    static func phpErrors(in file: URL, siteFolder: String, otherFolders: [String], limit: Int) -> [SiteError] {
        let own = folderPrefixes(of: siteFolder)
        let others = otherFolders.flatMap(folderPrefixes)

        return phpStyleErrors(text: tail(of: file), source: "php", file: file, limit: limit) { line in
            own.contains { line.contains($0) } && !others.contains { line.contains($0) }
        }
    }

    static func phpStyleErrors(text: String, source: String, file: URL, limit: Int, belongs: (Substring) -> Bool) -> [SiteError] {
        let serious = /PHP (Fatal error|Parse error|Recoverable fatal error)|Uncaught |WordPress database error/
        let stamp = /^\[(\d{2}-\w{3}-\d{4} \d{2}:\d{2}:\d{2})(?: ([^\]]+))?\]\s*/
        var errors: [SiteError] = []
        var formatters: [TimeZone: DateFormatter] = [:]

        for line in text.split(separator: "\n").reversed() where errors.count < limit {
            guard line.contains(serious), belongs(line) else {
                continue
            }

            let match = line.firstMatch(of: stamp)
            let time = match.map { String($0.output.1) }
            let zone = match?.output.2.flatMap { TimeZone(identifier: String($0)) ?? TimeZone(abbreviation: String($0)) } ?? .current
            let message = match.map { line[$0.range.upperBound...] } ?? line
            let dates = formatters[zone] ?? formatter("dd-MMM-yyyy HH:mm:ss", timeZone: zone)
            formatters[zone] = dates
            errors.append(SiteError(source: source, time: time, message: String(message.prefix(messageLength)), file: file, date: time.flatMap(dates.date(from:))))
        }

        return errors
    }

    // The access log of nginx: 127.0.0.1 - - [10/Nov/2026:11:00:00 +0100] "GET / HTTP/2.0" 500 ...
    static func failedRequests(in file: URL, limit: Int) -> [SiteError] {
        let entry = #/\[([^\]]+)\] "([A-Z]+) ([^ "]+)[^"]*" (\d{3})\s/#
        let dates = formatter("dd/MMM/yyyy:HH:mm:ss Z", timeZone: .current)
        var errors: [SiteError] = []

        for line in tail(of: file).split(separator: "\n").reversed() where errors.count < limit {
            guard let match = line.firstMatch(of: entry), let status = Int(match.output.4), status >= 500 else {
                continue
            }

            let time = String(match.output.1)
            var error = SiteError(source: "request", time: time, level: "\(status)", message: "\(match.output.2) \(match.output.3) gave status \(status)", file: file, date: dates.date(from: time))
            error.request = ErrorRequest(method: String(match.output.2), path: String(match.output.3), status: status)
            errors.append(error)
        }

        return errors
    }

    // The hooks of the dump viewer catch each log line of Laravel with what ran: the URL and the
    // route, the command line or the job. The log file has none of these (issue #20). A caught line
    // belongs to the error with the same start of its message, at most 2 seconds from it. The
    // message of an error is one line. So only the first line of the caught text counts. Each
    // caught line serves one error. The log writes the time of an error without the part of a
    // second. The hooks catch the line just after it. So a line from 0 to 1 second after the
    // time of the error has the distance 0. The nearest pair goes first. The errors come newest
    // first. So of two errors at the same distance, the older one takes the older line.
    static let caughtSeconds: TimeInterval = 2
    static let caughtTextLength = 120

    static func withCaught(_ errors: [SiteError], lines: [CaughtLogLine]) -> [SiteError] {
        var merged = errors
        var pairs: [(error: Int, line: Int, distance: TimeInterval, date: Date)] = []
        let parts = lines.map { line in fixedParts(ofCaught: line.text) }

        for index in merged.indices where merged[index].source == "laravel" {
            guard let date = merged[index].date else {
                continue
            }

            for line in lines.indices where starts(merged[index].message, with: parts[line]) {
                let seconds = lines[line].date.timeIntervalSince(date)

                if abs(seconds) <= caughtSeconds {
                    pairs.append((index, line, seconds < 0 ? -seconds : max(0, seconds - 1), date))
                }
            }
        }

        pairs.sort { first, second in
            if first.distance != second.distance {
                return first.distance < second.distance
            }

            if first.date != second.date {
                return first.date < second.date
            }

            if first.error != second.error {
                return first.error > second.error
            }

            return (lines[first.line].date, first.line) < (lines[second.line].date, second.line)
        }

        var servedErrors: Set<Int> = []
        var takenLines: Set<Int> = []

        for pair in pairs where !servedErrors.contains(pair.error) && !takenLines.contains(pair.line) {
            let line = lines[pair.line]
            servedErrors.insert(pair.error)
            takenLines.insert(pair.line)

            switch line.kind {
            case .http:
                merged[pair.error].request = ErrorRequest(method: line.method ?? "GET", path: line.url.flatMap(path(ofURL:)) ?? line.target, status: nil, url: line.url, route: line.route)
            case .command:
                merged[pair.error].command = line.target
            case .job:
                merged[pair.error].job = line.target
            }
        }

        return merged
    }

    // Laravel can replace a part such as {id} of a message with a value of the context. The log
    // file then has the value. The caught text still has the part with its braces. So only the
    // text around such parts is fixed. It comes from the first line of the caught text. Each part
    // loses the spaces around it, because the message of an error has no space at its end.
    static func fixedParts(ofCaught text: String) -> [String] {
        var start = String(text.prefix { !$0.isNewline }.prefix(caughtTextLength))

        if let open = start.lastIndex(of: "{"), !start[open...].contains("}") {
            start = String(start[..<open])
        }

        return start.split(separator: /\{[^{}\s]+\}/, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // The message starts with the first fixed part and has the next parts after it in their order.
    static func starts(_ message: String, with parts: [String]) -> Bool {
        guard let first = parts.first, parts.contains(where: { !$0.isEmpty }), first.isEmpty || message.hasPrefix(first) else {
            return false
        }

        var rest = message.dropFirst(first.count)

        for part in parts.dropFirst() where !part.isEmpty {
            guard let range = rest.range(of: part) else {
                return false
            }

            rest = rest[range.upperBound...]
        }

        return true
    }

    // The path with the query, as the access log of nginx writes it. The hooks put the raw path
    // of the request after the host. URLComponents would encode characters such as [ and |.
    static func path(ofURL url: String) -> String? {
        guard let scheme = url.range(of: "://"), let start = url[scheme.upperBound...].firstIndex(of: "/") else {
            return nil
        }

        return String(url[start...])
    }

    // nginx writes a request at its end. Laravel writes the error before that. So the request of an
    // error is a failed request from 1 second before the error to 5 seconds after it. A request
    // that the hooks gave takes the nearest failed request with its own path, for the status.
    // Without the hooks, only an error with the frames of a web request takes a failed request. The
    // time alone does not prove the pair. So the error takes the request only when it has no other
    // failed request near it and the request has no other such error near it. A failed request
    // that an error took gives no entry of its own (issue #20).
    static let requestSecondsBefore: TimeInterval = 1
    static let requestSecondsAfter: TimeInterval = 5

    static func withRequests(_ errors: [SiteError]) -> [SiteError] {
        var merged = errors
        var taken: Set<Int> = []
        let laravel = merged.indices.filter { merged[$0].source == "laravel" && merged[$0].command == nil && merged[$0].job == nil && merged[$0].date != nil }

        func seconds(from error: Int, to request: Int) -> TimeInterval? {
            guard let date = merged[error].date, let end = merged[request].date else {
                return nil
            }

            return end.timeIntervalSince(date)
        }

        func failedRequests(near error: Int) -> [Int] {
            merged.indices.filter { other in
                guard merged[other].source == "request", !taken.contains(other), let after = seconds(from: error, to: other) else {
                    return false
                }

                if let known = merged[error].request, known.path != merged[other].request?.path {
                    return false
                }

                return after >= -requestSecondsBefore && after <= requestSecondsAfter
            }
        }

        for error in laravel where merged[error].request != nil {
            guard let request = failedRequests(near: error).min(by: { abs(seconds(from: error, to: $0) ?? 0) < abs(seconds(from: error, to: $1) ?? 0) }) else {
                continue
            }

            let status = merged[request].request?.status
            merged[error].request?.status = status
            taken.insert(request)
        }

        let withoutRequest = laravel.filter { merged[$0].request == nil && merged[$0].origin == .web }
        let near = withoutRequest.map(failedRequests(near:))

        for (error, requests) in zip(withoutRequest, near) where requests.count == 1 && near.filter({ $0.contains(requests[0]) }).count == 1 {
            merged[error].request = merged[requests[0]].request
            taken.insert(requests[0])
        }

        return merged.indices.filter { !taken.contains($0) }.map { merged[$0] }
    }

    // The log of a Node.js app has no fixed shape. A line with Error, Exception or ERR! counts,
    // with the lines of its stack trace.
    static func nodeErrors(in file: URL, limit: Int) -> [SiteError] {
        let lines = tail(of: file).split(separator: "\n", omittingEmptySubsequences: false)
        let serious = /\b(\w*Error|Exception)\b|ERR!|Unhandled/
        var errors: [SiteError] = []
        var index = lines.count - 1

        while index >= 0, errors.count < limit {
            let line = lines[index]

            if line.contains(serious), !line.trimmingCharacters(in: .whitespaces).hasPrefix("at ") {
                let trace = lines[(index + 1)...].prefix { $0.trimmingCharacters(in: .whitespaces).hasPrefix("at ") }.prefix(frames).map { String($0.trimmingCharacters(in: .whitespaces).prefix(frameLength)) }
                errors.append(SiteError(source: "node", time: nil, message: String(line.prefix(messageLength)), trace: trace.isEmpty ? nil : trace, file: file, date: nil))
            }

            index -= 1
        }

        return errors
    }

    public static func tail(of file: URL, bytes: Int = tailBytes) -> String {
        TerminalOutput.tailText(of: file, maximumBytes: bytes)
    }

    private static func modified(_ file: URL) -> Date {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    // A log full of errors has many entries. Each parser makes its formatter once.
    private static func formatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }
}
