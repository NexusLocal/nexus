import Foundation
import NexusCore
import NexusIPC
import Testing
@testable import NexusMCP

struct DumpTextTests {
    private static let utc = DumpTimeText(timeZone: TimeZone(identifier: "UTC")!)
    private static let now = Date(timeIntervalSince1970: 1_762_850_100)
    private static let started = Date(timeIntervalSince1970: 1_762_850_000)

    private static func request(_ id: String) -> DumpedRequest {
        DumpedRequest(id: id, kind: .http, method: "GET", target: "/\(id)", url: "https://shop.test/\(id)", host: "shop.test", site: "shop.test", started: started, dumpCount: 1, lastSeq: 1)
    }

    @Test func aWebRequestShowsItsURLStatusAndDuration() {
        var request = Self.request("checkout")
        request.status = 200
        request.duration = 0.184

        #expect(DumpText.header(of: request, now: Self.now, times: Self.utc) == "08:33:20  GET  https://shop.test/checkout  200  184 ms")
    }

    @Test func aRequestThatRunsHasNoStatus() {
        #expect(DumpText.header(of: Self.request("checkout"), now: Self.now, times: Self.utc) == "08:33:20  GET  https://shop.test/checkout")
    }

    @Test func aCommandShowsItsExitCodeAndItsPlace() {
        let command = DumpedRequest(id: "c1", kind: .command, target: "php artisan migrate", site: "shop.test", workspace: "fix", started: Self.started, exitCode: 0, duration: 65.2, dumpCount: 1)

        #expect(DumpText.header(of: command, now: Self.now, times: Self.utc) == "08:33:20  CLI  php artisan migrate  exit 0  1 min 5 s  workspace fix of shop.test")
    }

    @Test func aRequestOfAnEarlierDayShowsItsDate() {
        let tomorrow = Self.now.addingTimeInterval(86_400)

        #expect(DumpText.header(of: Self.request("checkout"), now: tomorrow, times: Self.utc).hasPrefix("2025-11-11 08:33:20  GET"))
    }

    @Test func theTimeFollowsTheTimeZone() {
        let amsterdam = DumpTimeText(timeZone: TimeZone(identifier: "Europe/Amsterdam")!)

        #expect(amsterdam.text(Self.started, now: Self.now) == "09:33:20")
    }

    @Test func aDumpShowsItsSourceAndItsText() {
        let dump = CaughtDump(requestID: "r1", seq: 1, time: Self.started, file: "/w/shop/app/Http/Controllers/CheckoutController.php", line: 42, text: "array:1 [\n  \"id\" => 7\n]\n")

        #expect(DumpText.lines(of: dump) == [
            "  dump at /w/shop/app/Http/Controllers/CheckoutController.php:42",
            "    array:1 [",
            "      \"id\" => 7",
            "    ]",
        ])
    }

    @Test func aDDWithALabelAndACutTextSaysSo() {
        let dump = CaughtDump(requestID: "r1", seq: 2, time: Self.started, kind: .dd, file: "/w/shop/resources/views/cart.blade.php", label: "cart", text: "\"a\"\n\n\"b\"", truncated: true)

        #expect(DumpText.lines(of: dump) == [
            "  dd \"cart\" at /w/shop/resources/views/cart.blade.php",
            "    \"a\"",
            "",
            "    \"b\"",
            "    [The text stops here, because the dump is larger than 64 KB.]",
        ])
    }

    @Test func aDumpWithoutASourceShowsOnlyItsKind() {
        #expect(DumpText.lines(of: CaughtDump(requestID: "r1", seq: 1, time: Self.started, text: "1")) == ["  dump", "    1"])
    }

    @Test func theJSONLineHoldsTheDumpAndItsRequestWithoutTheNumbersOfTheStore() throws {
        let dump = CaughtDump(requestID: "checkout", seq: 1, time: Self.started, text: "array:1 [\n  0 => 1\n]", number: 41)
        var request = Self.request("checkout")
        request.lastNumber = 41
        request.firstNumber = 40

        let line = try DumpText.json(request: request, dump: dump)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let caught = try #require(object["dump"] as? [String: Any])
        let header = try #require(object["request"] as? [String: Any])

        #expect(!line.contains("\n"))
        #expect(line.hasPrefix("{\"dump\":{"))
        #expect(line.contains("\"url\":\"https://shop.test/checkout\""))
        #expect(Set(object.keys) == ["dump", "request"])
        #expect(caught["text"] as? String == "array:1 [\n  0 => 1\n]")
        #expect(caught["seq"] as? Int == 1)
        #expect(caught["time"] as? String == "2025-11-11T08:33:20Z")
        #expect(header["site"] as? String == "shop.test")
        #expect(header["lastSeq"] as? Int == 1)
        #expect(!line.contains("umber"))
        #expect(CaughtDumpLine(request: request, dump: dump).dump.number == 0)
    }

    // The texts of a block are DumpBlock.title and DumpBlock.message. A block of a kind that is
    // switched off does not show.
    @Test func theNotesShowCatchDumpsTheProblemAndTheBlocksOfTheSite() {
        let blog = DumpBlock(host: "blog.test", reason: .userIni, file: "/w/blog/.user.ini", place: DumpPlace(site: "blog.test"))
        let shop = DumpBlock(host: "shop.test", reason: .varDumperFormat, file: "/w/shop/.env", place: DumpPlace(site: "shop.test"))
        let fix = DumpBlock(host: "fix.shop.test", reason: .varDumperFormat, place: DumpPlace(site: "shop.test", workspace: "fix"))
        let list = DumpList(
            requests: [],
            settings: DumpSettings(catchLogs: true),
            blocked: [blog, shop, fix],
            receiving: true,
            problem: "Nexus catches no dumps, because nexusd cannot listen on its socket.\nThe second line."
        )

        let catching = DumpList(requests: [], settings: DumpSettings(catchDumps: true, catchLogs: true),blocked: [blog, shop, fix], receiving: true)

        #expect(DumpText.notes(of: list.state, place: DumpPlace(site: "shop.test")) == [
            "Catch dumps is off. So Nexus catches no new dumps. Turn it on with: nexus dumps settings --catch-dumps on",
            "Warning: Nexus catches no dumps, because nexusd cannot listen on its socket.",
            "Warning: The second line.",
        ])
        #expect(DumpText.notes(of: list.state, place: nil).last == "Warning: \(blog.title). \(blog.message)")
        #expect(DumpText.notes(of: list.state, place: nil).count == 4)
        #expect(DumpText.notes(of: catching.state, place: DumpPlace(site: "shop.test")) == ["Warning: \(shop.title). \(shop.message)"])
        #expect(DumpText.notes(of: catching.state, place: DumpPlace(site: "shop.test", workspace: "fix")) == ["Warning: \(fix.title). \(fix.message)"])
        #expect(DumpText.notes(of: catching.state, place: nil).count == 3)
    }

    @Test func aListThatCatchesHasNoNotes() {
        let list = DumpList(requests: [Self.request("r1")], settings: DumpSettings(catchDumps: true, catchLogs: true),receiving: true)

        #expect(DumpText.notes(of: list.state, place: nil).isEmpty)
    }

    @Test func anEmptyListSaysSo() {
        #expect(DumpText.noRequests(of: nil) == "Nexus has no requests.")
        #expect(DumpText.noRequests(of: "fix.shop.test") == "Nexus has no requests of fix.shop.test.")
    }

    @Test func theSettingsShowOnEachLine() {
        #expect(DumpText.lines(of: DumpSettings(catchDumps: false, catchQueries: true, catchLogs: false, catchJobs: true, catchHTTP: true, pageMode: .always, commands: true)) == [
            "Catch dumps       off",
            "Catch queries     on",
            "Catch HTTP calls  on",
            "Catch log lines   off",
            "Catch queue jobs  on",
            "Page              always (All requests)",
            "Commands          on",
        ])
    }

    @Test func aJobOfAWorkerShowsItsTryItsQueueItsWorkerAndItsRequest() {
        let job = JobRun(system: .laravel, name: "App\\Jobs\\SyncStock", queue: "default", connection: "redis", attempt: 3, maxTries: 3, outcome: .failed, command: "php artisan queue:work", queuedBy: "checkout")
        let request = DumpedRequest(id: "j1", kind: .job, target: "App\\Jobs\\SyncStock", site: "shop.test", started: Self.started, duration: 0.22, logCount: 1, job: job)

        #expect(DumpText.header(of: request, now: Self.now, times: Self.utc) == "08:33:20  JOB  App\\Jobs\\SyncStock  try 3 of 3  220 ms  shop.test")
        #expect(DumpText.details(of: request) == [
            "  Queue   default · redis",
            "  Worker  php artisan queue:work",
            "  From    request checkout",
            "  1 log line",
        ])
    }

    @Test func aWordPressJobShowsItsSystem() {
        let cron = DumpedRequest(id: "c1", kind: .job, target: "wp_scheduled_delete", started: Self.started, job: JobRun(system: .cron, name: "wp_scheduled_delete"))

        #expect(DumpText.header(of: cron, now: Self.now, times: Self.utc) == "08:33:20  CRON  wp_scheduled_delete")
    }

    @Test func onlyARequestWithOtherKindsGetsItsCountsAndReadDumpsAlwaysGetsTheID() {
        var request = Self.request("checkout")

        #expect(DumpText.details(of: request).isEmpty)
        #expect(DumpText.details(of: request, id: true) == ["  request checkout · 1 dump"])

        request.dumpCount = 0
        request.queryCount = 1
        request.queryMilliseconds = 0.84
        request.droppedQueries = 1

        #expect(DumpText.details(of: request, locale: Locale(identifier: "en_US_POSIX")) == ["  1 query in 0.84 ms", "  Nexus did not keep 1 more query."])
    }

    @Test func eachQueryGetsTheTagOfItsGroupAsTheAppShowsIt() {
        let duplicates = (1...3).map { seq in CaughtDump(requestID: "r1", seq: seq, time: Self.started, kind: .query, file: "/w/a.php", line: seq, text: "select 1", milliseconds: 120) }
        let posts = (4...8).map { seq in CaughtDump(requestID: "r1", seq: seq, time: Self.started, kind: .query, file: "/w/b.php", line: 9, text: "SELECT * FROM wp_posts WHERE ID = \(seq % 7)", milliseconds: 0.2) }
        let copy = CaughtDump(requestID: "r1", seq: 9, time: Self.started, kind: .query, file: "/w/c.php", line: 3, text: "SELECT * FROM wp_posts WHERE ID = 4", milliseconds: 0.2)
        let tags = EntryTags(duplicates + posts + [copy])

        #expect(tags.texts(of: duplicates[0]) == ["duplicate · 3×", "slow"])
        #expect(tags.texts(of: posts[0]) == ["N+1 · 5×"])
        #expect(tags.texts(of: posts[1]) == ["N+1 · 5×"])
        #expect(tags.texts(of: copy) == ["duplicate"])
        #expect(tags.note(after: posts[0]) == "This line runs the same query 5 times with other values. One query for all values is faster.")
        #expect(tags.note(after: posts[1]) == nil)
        #expect(tags.note(after: duplicates[0]) == nil)
    }

    @Test func aLogLineShowsItsLevelItsChannelAndItsContextAsText() {
        let tree = #"""
        {"kind":"array","count":4,"children":[
          {"kind":"string","key":"note","value":"Leave it","cut":12},
          {"kind":"object","key":"exception","class":"App\\Exceptions\\InvoiceMissing","ref":412,"cut":2,"children":[
            {"kind":"string","key":"message","access":"protected","value":"No invoice."},
            {"kind":"array","key":"trace","access":"private","count":0}
          ]},
          {"kind":"object","key":"0","index":true,"class":"App\\Models\\Order","ref":7,"refersTo":7},
          {"kind":"null","key":"coupon"}
        ]}
        """#
        let log = CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .log, file: "/w/shop/app/Services/PriceApi.php", line: 58, label: "warning", text: "The price API answered slowly.\nIt took 1.24 s.", treeJSON: tree, detail: "PHP warning", truncated: true)

        #expect(DumpText.lines(of: log) == [
            "  log  warning (PHP warning)  The price API answered slowly.  at /w/shop/app/Services/PriceApi.php:58",
            "    It took 1.24 s.",
            "    [The message stops here, because it is larger than 64 KB.]",
            "    array:4 [",
            "      \"note\" => \"Leave it\"…12",
            "      \"exception\" => App\\Exceptions\\InvoiceMissing {#412",
            "        #message: \"No invoice.\"",
            "        -trace: []",
            "        …2",
            "      }",
            "      0 => App\\Models\\Order {#7}",
            "      \"coupon\" => null",
            "    ]",
        ])
    }

    @Test func aJobRowShowsItsLabelItsClassItsTimeAndItsQueue() {
        let sync = CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .job, file: "/w/shop/app/Http/Controllers/CheckoutController.php", line: 61, label: "sync", text: "App\\Jobs\\UpdateStock", milliseconds: 12, detail: "sync")

        #expect(DumpText.lines(of: sync) == ["  job  sync  App\\Jobs\\UpdateStock  12 ms  sync  at /w/shop/app/Http/Controllers/CheckoutController.php:61"])
    }

    @Test func aSyncJobThatThrewShowsAsFailed() {
        let failed = CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .job, file: "/w/shop/app/Http/Controllers/CheckoutController.php", line: 61, label: "failed", text: "App\\Jobs\\UpdateStock", milliseconds: 12, detail: "sync")

        #expect(DumpText.lines(of: failed) == ["  job  failed  App\\Jobs\\UpdateStock  12 ms  sync  at /w/shop/app/Http/Controllers/CheckoutController.php:61"])
    }

    @Test func aBlockForSaveQueriesNamesItsFile() {
        let block = DumpBlock(host: "blog.test", reason: .savequeries, file: "/w/blog/wp-config.php", place: DumpPlace(site: "blog.test"))
        let list = DumpList(requests: [], settings: DumpSettings(catchDumps: true, catchQueries: true, pageMode: .automatic, commands: true), blocked: [block], receiving: true)
        let withoutQueries = DumpList(requests: [], settings: DumpSettings(catchDumps: true, catchLogs: true),blocked: [block], receiving: true)

        #expect(DumpText.notes(of: list.state, place: nil) == ["Warning: \(block.title). \(block.message)"])
        #expect(DumpText.notes(of: withoutQueries.state, place: nil).isEmpty)
        #expect(block.message.hasPrefix("The wp-config.php of blog.test sets SAVEQUERIES to false."))
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let service = "/w/shop/app/Services/PaymentService.php"

    private static func call(_ seq: Int = 1, method: String = "GET", _ address: String = "https://api.example/rates", milliseconds: Double? = 90, detail: String? = "200", data: HTTPCallData? = nil) throws -> CaughtDump {
        let tree = try data.map { data in String(decoding: try JSONEncoder().encode(data), as: UTF8.self) }
        return CaughtDump(requestID: "r1", seq: seq, time: started, kind: .http, file: service, line: 57, label: method, text: address, treeJSON: tree, milliseconds: milliseconds, detail: detail)
    }

    private static func failedPayment(body: String) throws -> CaughtDump {
        try call(method: "POST", "https://payments.example/v2/payments", milliseconds: 312.4, detail: "422", data: HTTPCallData(
            requestHeaders: [HTTPCallData.Header(name: "Accept", value: "application/json"), HTTPCallData.Header(name: "Authorization", value: nil)],
            requestBody: #"{"amount":"0.00"}"#,
            requestBytes: 17,
            reason: "Unprocessable Content",
            type: "application/json",
            bytes: 71,
            body: body
        ))
    }

    @Test func aRequestCountsItsHTTPCallsWithTheirTime() {
        var request = Self.request("checkout")
        request.queryCount = 2
        request.queryMilliseconds = 3
        request.httpCount = 5
        request.httpMilliseconds = 1900
        request.logCount = 1
        request.droppedCalls = 12

        #expect(DumpText.details(of: request, locale: Self.posix) == ["  1 dump · 2 queries in 3 ms · 5 HTTP calls in 1.9 s · 1 log line", "  Nexus did not keep 12 more calls."])
    }

    @Test func anHTTPCallShowsOnOneLineWithItsTags() throws {
        let calls = [try Self.call(1, milliseconds: 90), try Self.call(2, milliseconds: 1400), try Self.call(3, method: "POST", "https://blog.example/ping", milliseconds: nil, detail: "not awaited")]
        let tags = EntryTags(calls)

        #expect(calls.flatMap { call in DumpText.lines(of: call, tags: tags, locale: Self.posix) } == [
            "  http  90 ms  duplicate · 2×  GET https://api.example/rates  200  at \(Self.service):57",
            "  http  1.4 s  duplicate · 2×  slow  GET https://api.example/rates  200  at \(Self.service):57",
            "  http  POST https://blog.example/ping  not awaited  at \(Self.service):57",
        ])
        #expect(tags.markNames(of: calls[1]) == ["duplicate", "slow"])
        #expect(tags.markNames(of: calls[2]).isEmpty)
    }

    @Test func aFailedCallAlsoShowsItsAnswerOrItsError() throws {
        let refused = try Self.failedPayment(body: #"{"error":"The amount is too low."}"#)
        let noAnswer = try Self.call(milliseconds: 30_000, detail: "no answer", data: HTTPCallData(error: "cURL error 28: Operation timed out"))
        let empty = try Self.call(detail: "500", data: HTTPCallData(bytes: 0))
        let withoutData = try Self.call(detail: "500")

        #expect(DumpText.lines(of: refused, tags: EntryTags([refused]), locale: Self.posix) == [
            "  http  312 ms  failed  POST https://payments.example/v2/payments  422  at \(Self.service):57",
            #"    {"error":"The amount is too low."}"#,
        ])
        #expect(DumpText.lines(of: noAnswer, tags: EntryTags([noAnswer]), locale: Self.posix) == [
            "  http  30.0 s  failed  slow  GET https://api.example/rates  no answer  at \(Self.service):57",
            "    cURL error 28: Operation timed out",
        ])
        #expect(DumpText.lines(of: empty, tags: EntryTags([empty]), locale: Self.posix).last == "    [This answer has no data.]")
        #expect(DumpText.lines(of: withoutData, tags: EntryTags([withoutData]), locale: Self.posix).count == 1)
    }

    @Test func eachLineOfAnAnswerWithTheLineEndsOfWindowsHasItsIndent() throws {
        let call = try Self.failedPayment(body: "<p>\r\nBusy\r\n</p>\r\n")

        #expect(DumpText.lines(of: call, tags: EntryTags([call]), locale: Self.posix).dropFirst() == ["    <p>", "    Busy", "    </p>"])
        #expect(DumpText.lines(of: call, tags: EntryTags([call]), callDetail: .full(), locale: Self.posix).suffix(4) == ["      <p>", "      Busy", "      </p>", ""])
    }

    @Test(arguments: [(2000, false), (2001, true)])
    func aFailedCallShowsAtMostTheFirst2000CharactersOfItsAnswer(length: Int, isCut: Bool) throws {
        let call = try Self.failedPayment(body: String(repeating: "é", count: length))

        let lines = DumpText.lines(of: call, tags: EntryTags([call]))

        #expect(lines[1] == "    " + String(repeating: "é", count: 2000))
        #expect(lines.dropFirst(2) == (isCut ? ["    [The text stops here after 2,000 characters.]"] : []))
    }

    @Test func theFullFormOfACallShowsItsHeadersAndItsBodies() throws {
        let call = try Self.failedPayment(body: #"{"error":"The amount is too low."}"#)

        #expect(DumpText.fullLines(of: [call], tags: EntryTags([call]), room: 60_000, locale: Self.posix) == [
            "  http  312 ms  failed  POST https://payments.example/v2/payments  422  at \(Self.service):57",
            "    Request headers",
            "      Accept: application/json",
            "      Authorization: Hidden by Nexus",
            "    Data",
            "      {",
            #"        "amount": "0.00""#,
            "      }",
            "    Answer  422 Unprocessable Content · application/json · 71 bytes",
            "    Answer data",
            "      {",
            #"        "error": "The amount is too low.""#,
            "      }",
        ])
    }

    @Test func theFullFormSaysWhyAPartIsMissing() throws {
        let streamed = try Self.call(data: HTTPCallData(type: "text/event-stream", streamed: true))
        let noAnswer = try Self.call(detail: "no answer", data: HTTPCallData(error: "Could not resolve host"))
        let notAwaited = try Self.call(milliseconds: nil, detail: "not awaited", data: HTTPCallData())
        let broken = CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .http, label: "GET", text: "https://api.example/", treeJSON: #"{"requestHeaders":[["#, detail: "200")

        func detail(of call: CaughtDump) -> [String] {
            Array(DumpText.lines(of: call, tags: EntryTags([call]), callDetail: .full(), locale: Self.posix).dropFirst())
        }

        #expect(detail(of: streamed) == ["    Data", "      [This call has no data.]", "    Answer  200 · text/event-stream", "    Answer data", "      [\(HTTPCallText.streamedAnswer)]"])
        #expect(detail(of: noAnswer) == ["    Data", "      [This call has no data.]", "    Answer  no answer · Could not resolve host"])
        #expect(detail(of: notAwaited) == ["    Data", "      [This call has no data.]", "    Answer  not awaited", "      [\(HTTPCallText.notAwaited)]"])
        #expect(detail(of: broken) == ["    [\(HTTPCallText.noDetail)]"])
    }

    @Test(arguments: [
        ([], 100, Int.max),
        ([40, 60], 100, .max),
        ([10, 500, 500], 100, 45),
        ([10, 20, 500], 100, 70),
        ([500], 0, 0),
    ])
    func theSmallBodiesLeaveTheirRoomToTheLargeBodies(sizes: [Int], room: Int, limit: Int) {
        #expect(DumpText.sharedLimit(of: sizes, room: room) == limit)
    }

    @Test func aRedirectedCallShowsTheAddressOfItsAnswer() throws {
        let call = try Self.call(data: HTTPCallData(reason: "OK", finalAddress: "https://api.example/login"))

        #expect(DumpText.lines(of: call, tags: EntryTags([call]), callDetail: .full(), locale: Self.posix).contains("    Answer  200 OK · https://api.example/login"))
    }

    @Test func theJSONLineOfACallHoldsItsMarksAndItsTree() throws {
        let call = try Self.failedPayment(body: "{}")
        let tags = EntryTags([call])

        let line = try DumpText.json(request: Self.request("r1"), dump: call, marks: tags.markNames(of: call))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let caught = try #require(object["dump"] as? [String: Any])

        #expect(object["marks"] as? [String] == ["failed"])
        #expect(caught["kind"] as? String == "http")
        #expect(caught["label"] as? String == "POST")
        #expect(caught["detail"] as? String == "422")
        #expect(caught["tree"] as? String == call.treeJSON)
    }
}

private extension DumpText {
    static func lines(of entry: CaughtDump) -> [String] {
        lines(of: entry, tags: EntryTags([entry]))
    }
}
