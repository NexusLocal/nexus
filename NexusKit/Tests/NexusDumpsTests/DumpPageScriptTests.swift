import Foundation
import JavaScriptCore
import NexusCore
import Testing
@testable import NexusDumps

// The page computes the marks and the texts itself. These tests run its script in JavaScriptCore
// and compare it with QueryMarks and DumpEntryText, as the app uses them.
struct DumpPageScriptTests {
    private static let started = Date(timeIntervalSince1970: 1_762_850_000)
    private static let controller = "/w/shop/app/Http/Controllers/CheckoutController.php"
    private static let english = Locale(identifier: "en_US")

    private static func query(_ seq: Int, _ text: String, pattern: String? = nil, file: String? = controller, line: Int? = 38, milliseconds: Double? = 0.84) -> CaughtDump {
        CaughtDump(requestID: "r1", seq: seq, time: started, kind: .query, file: file, line: line, label: "mysql", text: text, milliseconds: milliseconds, pattern: pattern, number: seq)
    }

    private func page() throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript(DumpPage.logicScript)
        #expect(context.exception == nil)
        return context
    }

    // The value goes in as the JSON that the page gets from nexusd.
    private func run(_ expression: String, with value: some Encodable, in context: JSContext) throws -> String {
        let json = String(decoding: try #require(PageResponse.encodedJSON(value)), as: UTF8.self)
        context.setObject(json, forKeyedSubscript: "input" as NSString)
        let result = context.evaluateScript("(() => { const value = JSON.parse(input); return \(expression); })()")
        #expect(context.exception == nil, "\(context.exception?.toString() ?? "")")
        return result?.toString() ?? ""
    }

    @Test func theWholeScriptOfThePageCompiles() throws {
        let context = try #require(JSContext())
        let html = DumpPage.html(token: "t", nonce: "n", title: "Nexus Dumps")
        let start = try #require(html.range(of: "<script nonce=\"n\">\n"))
        let end = try #require(html.range(of: "</script>", options: .backwards))
        context.setObject(String(html[start.upperBound..<end.lowerBound]), forKeyedSubscript: "source" as NSString)

        let result = context.evaluateScript("new Function(source); 'compiles'")

        #expect(context.exception == nil, "\(context.exception?.toString() ?? "")")
        #expect(result?.toString() == "compiles")
    }

    @Test(arguments: [
        "select * from `carts` where `user_id` = 7 limit 1",
        "select * from wp_2_posts where ID = 12 and post_status = 'publish'",
        "select 'it''s', \"a\\\"b\", 3.14, 2fa_codes, x1, -5 from t",
        "select `a``b`, `c\\` from t where d = 'x\\' y' and e = 0.5e3",
        "select 12.5.3, 1.x, a.1, 7. from t",
        "select é1, ü 2, '😀', 5 from t",
        "select 'no end",
        "select 'ends with a backslash \\",
        "update `posts` set `views` = `views` + 1 where `id` in (1, 2, 3)",
        "",
    ])
    func thePatternOfThePageIsThePatternOfQueryMarks(_ sql: String) throws {
        let context = try page()

        #expect(try run("sqlPattern(value)", with: sql, in: context) == QueryMarks.pattern(of: sql))
    }

    @Test func theMarksOfThePageAreTheMarksOfQueryMarks() throws {
        let laravel = (1...6).map { seq in Self.query(seq, "select * from `products` where `id` = \(seq) limit 1", pattern: "select * from `products` where `id` = ? limit 1", file: "/w/shop/app/Models/CartItem.php", line: 24) }
        let wordPress = (7...11).map { seq in Self.query(seq, "SELECT * FROM wp_postmeta WHERE post_id = \(seq * 10)", file: "/w/blog/wp-content/plugins/shop/shop.php", line: 88) }
        let sameText = (12...16).map { seq in Self.query(seq, "select * from `settings` where `key` = 'currency' limit 1", line: 31) }
        let fourOnly = (17...20).map { seq in Self.query(seq, "select * from `tags` where `id` = \(seq)", line: 40) }
        let withoutSource = [Self.query(21, "select 1", file: nil, line: nil), Self.query(22, "select 1", file: nil, line: nil, milliseconds: nil)]
        let slow = [Self.query(23, "select count(*) from `orders`", line: 51, milliseconds: 142), Self.query(24, "select count(*) from `orders` where 1", line: 52, milliseconds: 99.99)]
        let log = CaughtDump(requestID: "r1", seq: 25, time: Self.started, kind: .log, label: "error", text: "select 1", number: 25)
        let entries = laravel + wordPress + sameText + fourOnly + withoutSource + slow + [log]
        let context = try page()

        let marks = try run("JSON.stringify(Object.fromEntries(queryMarks(value)))", with: entries, in: context)
        let decoded = try JSONDecoder().decode([String: [String]].self, from: Data(marks.utf8))
        let expected = QueryMarks(entries).entries.mapValues { marks in marks.sorted().map(\.rawValue) }

        #expect(decoded == expected)
        #expect(decoded["r1-1"] == ["n_plus_one"])
        #expect(decoded["r1-7"] == ["n_plus_one"])
        #expect(decoded["r1-12"] == ["duplicate"])
        #expect(decoded["r1-17"] == nil)
        #expect(decoded["r1-21"] == ["duplicate"])
        #expect(decoded["r1-23"] == ["slow"])
        #expect(decoded["r1-24"] == nil)
    }

    @Test func theQueriesTabGroupsAnNPlusOneLineAndTheSameTextAtTheirFirstQuery() throws {
        let first = Self.query(1, "select * from `carts` where `user_id` = 7 limit 1")
        let items = (2...13).map { seq in Self.query(seq, "select * from `products` where `id` = \(seq) limit 1", pattern: "select * from `products` where `id` = ? limit 1", file: "/w/shop/app/Models/CartItem.php", line: 24, milliseconds: 0.8) }
        let settings = [Self.query(14, "select * from `settings` where `key` = 'currency' limit 1", line: 31, milliseconds: 0.5), Self.query(16, "select * from `settings` where `key` = 'currency' limit 1", line: 31, milliseconds: 0.6)]
        let slow = Self.query(15, "select count(*) from `orders`", line: 51, milliseconds: 142)
        let entries = [first] + items + [settings[0], slow, settings[1]]
        let context = try page()

        let rows = try run("JSON.stringify(queryRows(value).map((row) => [row.queries.map((query) => query.seq), row.tags, row.slow, row.milliseconds == null ? null : millisecondsText(row.milliseconds, 'en-US'), row.text, row.hint]))", with: entries, in: context)
        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(rows.utf8)) as? [[Any]])
        let app = QueryRow.rows(of: entries, marks: QueryMarks(entries)) { entry in entry }

        #expect(decoded.map { row in row[0] as? [Int] ?? [] } == app.map { row in row.entries.map(\.seq) })
        #expect(decoded.map { row in row[3] as? String } == app.map { row in DumpEntryText.milliseconds(row.milliseconds, locale: Self.english) })
        let nPlusOneTag = try #require(DumpEntryText.groupTag(.nPlusOne, count: 12))
        let duplicateTag = try #require(DumpEntryText.groupTag(.duplicate, count: 2))

        #expect(decoded[1][1] as? [String] == [nPlusOneTag])
        #expect(decoded[1][4] as? String == "select * from `products` where `id` = ? limit 1")
        #expect(decoded[1][5] as? String == DumpEntryText.nPlusOneNote(count: 12, isLaravel: true))
        #expect(decoded[2][1] as? [String] == [duplicateTag])
        #expect(decoded[2][5] is NSNull)
        #expect(decoded[3][1] as? [String] == ["slow"])
        #expect(decoded[3][2] as? Bool == true)
        #expect(decoded[3][3] as? String == "142 ms")
    }

    @Test func aDuplicateWhoseCopyIsInAnNPlusOneGroupIsASingleRowWithItsTag() throws {
        let items = (1...5).map { seq in Self.query(seq, "select * from `items` where `id` = \(seq)", pattern: "select * from `items` where `id` = ?", line: 24) }
        let again = Self.query(6, "select * from `items` where `id` = 1", pattern: "select * from `items` where `id` = ?", line: 90)
        let entries = items + [again]
        let context = try page()

        let rows = try run("JSON.stringify(queryRows(value).map((row) => [row.queries.map((query) => query.seq), row.tags]))", with: entries, in: context)
        let app = QueryRow.rows(of: entries, marks: QueryMarks(entries)) { entry in entry }

        #expect(rows == #"[[[1,2,3,4,5],["N+1 · 5×"]],[[6],["duplicate"]]]"#)
        #expect(app.map { row in row.entries.map(\.seq) } == [[1, 2, 3, 4, 5], [6]])
        #expect(app.map(\.kind) == [.nPlusOne, .single])
    }

    @Test func anNPlusOneLineWithoutAPatternHasNoLaravelHint() throws {
        let entries = (1...5).map { seq in Self.query(seq, "SELECT * FROM wp_postmeta WHERE post_id = \(seq)", file: "/w/blog/wp-content/themes/shop/functions.php", line: 12) }
        let context = try page()

        #expect(try run("queryRows(value)[0].hint", with: entries, in: context) == "This line runs the same query 5 times with other values. One query for all values is faster.")
        #expect(try run("queryRows(value)[0].text", with: entries, in: context) == "SELECT * FROM wp_postmeta WHERE post_id = ?")
    }

    @Test(arguments: [0.084, 0.125, 0.84, 0.994, 0.996, 2.25, 9.6, 9.65, 38.44, 99.94, 99.96, 142.4, 142.5, 999.4, 999.6, 1450])
    func theTimeOfAQueryIsTheTimeOfTheApp(milliseconds: Double) throws {
        #expect(try run("millisecondsText(value, 'en-US')", with: milliseconds, in: try page()) == DumpEntryText.milliseconds(milliseconds, locale: Self.english))
    }

    private static func call(_ seq: Int, method: String = "GET", _ address: String = "https://api.example/rates", milliseconds: Double? = 90, detail: String? = "200", mark: String? = nil, tree: String? = nil) -> CaughtDump {
        CaughtDump(requestID: "r1", seq: seq, time: started, kind: .http, file: "/w/shop/app/Services/Rates.php", line: 12, label: method, text: address, treeJSON: tree, milliseconds: milliseconds, detail: detail, ref: mark, number: seq)
    }

    private static let calls = [
        call(1),
        call(2, method: "POST", "https://payments.example/v2/payments", milliseconds: 312.4, detail: "422"),
        call(3, milliseconds: 1200, detail: "503"),
        call(4, method: "POST", "https://payments.example/v2/payments", milliseconds: 999.9, detail: "201"),
        call(5, "https://slow.example/", milliseconds: 1000, detail: "302"),
        call(6, "https://gone.example/", milliseconds: 30_000, detail: "no answer"),
        call(7, method: "POST", "https://blog.example/ping", milliseconds: nil, detail: "not awaited"),
        call(8, "https://odd.example/", detail: "4e2"),
        call(9, "https://odd.example/none", detail: nil),
        query(10, "select 1", milliseconds: 5000),
        call(11, "https://user.example/?token=<hidden>", mark: "a1"),
        call(12, "https://user.example/?token=<hidden>", mark: "b2"),
        call(13, "https://user.example/?token=<hidden>", mark: "a1"),
    ]

    @Test func theMarksOfACallAreTheMarksOfHTTPCallMarks() throws {
        let marks = try run("JSON.stringify(Object.fromEntries(callMarks(value)))", with: Self.calls, in: try page())

        let decoded = try JSONDecoder().decode([String: [String]].self, from: Data(marks.utf8))

        #expect(decoded == HTTPCallMarks(Self.calls).entries.mapValues { marks in marks.sorted().map(\.rawValue) })
        #expect(decoded["r1-1"] == ["duplicate"])
        #expect(decoded["r1-3"] == ["failed", "duplicate", "slow"])
        #expect(decoded["r1-4"] == nil)
        #expect(decoded["r1-6"] == ["failed", "slow"])
        #expect(decoded["r1-11"] == ["duplicate"])
        #expect(decoded["r1-12"] == nil)
    }

    @Test func theColorOfAStatusIsTheColorOfTheApp() throws {
        let names: [HTTPStatusTone: String] = [.success: "green", .warning: "orange", .error: "red", .neutral: "gray"]
        let context = try page()

        for call in Self.calls where call.kind == .http {
            #expect(try run("callTone(value)", with: call, in: context) == names[HTTPCallStatus(call.detail).tone])
        }
    }

    @Test func theHTTPCallsTabHasTheRowsOfTheApp() throws {
        let rows = try run("JSON.stringify(callRows(value).map((row) => [row.calls.map((call) => call.seq), row.tags, row.shown.detail ?? null, row.milliseconds === null ? null : millisecondsText(row.milliseconds, 'en-US')]))", with: Self.calls, in: try page())

        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(rows.utf8)) as? [[Any]])
        let app = HTTPCallRow.rows(of: Self.calls, marks: HTTPCallMarks(Self.calls)) { call in call }

        #expect(decoded.map { row in row[0] as? [Int] } == app.map { row in row.entries.map(\.seq) })
        #expect(decoded.map { row in row[1] as? [String] } == app.map { row in row.tags.map(\.text) })
        #expect(decoded.map { row in row[2] as? String } == app.map { row in row.status.text })
        #expect(decoded.map { row in row[3] as? String } == app.map { row in row.milliseconds.map { milliseconds in DumpEntryText.milliseconds(milliseconds, locale: Self.english) } })
        #expect(decoded[0][0] as? [Int] == [1, 3])
        #expect(decoded[0][1] as? [String] == ["failed", "duplicate · 2×", "slow"])
        #expect(decoded[0][2] as? String == "503")
    }

    @Test(arguments: [
        (#"{"requestHeaders":[["Accept","*/*"],["Authorization",null]],"requestBody":"a=1","requestBytes":3,"reason":"OK","type":"application/json","bytes":70000,"body":"{","cut":true}"#, "200"),
        (#"{"requestBytes":12000,"type":"image/png","bytes":3400000}"#, "200"),
        (#"{"type":"text/event-stream","streamed":true}"#, "200"),
        (#"{"error":"cURL error 6: Could not resolve host"}"#, "no answer"),
        (#"{"reason":"OK","finalAddress":"https://api.example/login","body":"Log in"}"#, "200"),
        (#"{"requestHeaders":{"Accept":"*/*"},"bytes":"many","cut":1,"body":""}"#, "404"),
        (#"{"requestHeaders":[["Accept",12]]}"#, "not awaited"),
        ("{}", "204"),
        ("[]", "200"),
        ("null", "200"),
        (#"{"requestHeaders":[["#, "500"),
        (nil, "200"),
        ("{}", nil),
    ] as [(String?, String?)])
    func anOpenedCallShowsThePartsOfTheApp(tree: String?, detail: String?) throws {
        let call = Self.call(1, detail: detail, tree: tree)
        let status = HTTPCallStatus(detail)
        let context = try page()

        let data = call.decodedCall()
        let lines = HTTPCallText.answerLines(status: status, data: data, locale: Self.english).map { line in "\(line.key)=\(line.value)" }
        let headers = data?.requestHeaders.map { header in "\(header.name)=\(header.value ?? "null")" }

        #expect(try run("callAnswerLines(value, callData(value), 'en-US').map((line) => line.join('=')).join('|')", with: call, in: context) == lines.joined(separator: "|"))
        #expect(try run("callHasAnswer(value)", with: call, in: context) == String(HTTPCallText.hasAnswer(status: status)))
        #expect(try run("String(callData(value)?.requestHeaders.map((header) => `${header.name}=${header.value}`).join('|') ?? null)", with: call, in: context) == headers?.joined(separator: "|") ?? "null")

        guard let data else {
            #expect(try run("callData(value) === null", with: call, in: context) == "true")
            return
        }

        #expect(try run("String(callDataNote(callData(value), 'en-US'))", with: call, in: context) == HTTPCallText.dataNote(data, locale: Self.english) ?? "null")
        #expect(try run("String(callAnswerNote(callData(value), 'en-US'))", with: call, in: context) == HTTPCallText.answerNote(data, locale: Self.english) ?? "null")
        #expect(try run("String(callData(value).body)", with: call, in: context) == data.body ?? "null")
        #expect(try run("callHasData(callData(value))", with: call, in: context) == String(HTTPCallText.hasData(data)))
    }

    @Test(arguments: [
        (#"{"type":"text/event-stream","streamed":true}"#, "200"),
        (#"{"error":"Could not resolve host"}"#, "no answer"),
        (#"{"finalAddress":"https://api.example/loop"}"#, "no answer"),
        ("{}", "no answer"),
        ("{}", "not awaited"),
        ("{}", "200"),
        (nil, "200"),
    ] as [(String?, String)])
    func theHintOfAnOpenedCallIsTheHintOfTheApp(tree: String?, detail: String) throws {
        let call = Self.call(1, detail: detail, tree: tree)

        #expect(try run("String(callHint(value, callData(value)))", with: call, in: try page()) == HTTPCallText.hint(status: HTTPCallStatus(detail), data: call.decodedCall()) ?? "null")
    }

    @Test func thePageUsesTheTextsOfAnOpenedCallOfTheApp() {
        let html = DumpPage.html(token: "t", nonce: "n", title: "Nexus Dumps")

        for text in [HTTPCallText.requestHeadersTitle, HTTPCallText.dataTitle, HTTPCallText.answerTitle, HTTPCallText.answerDataTitle, HTTPCallText.notAwaited, HTTPCallText.noDetail, HTTPCallText.shortenedAddress, HTTPCallText.copyAddressHelp, HTTPCallText.copyDataHelp, HTTPCallText.copyAnswerHelp, LinkRequestText.hiddenValue] {
            #expect(html.contains("\"\(text)\""), "\(text)")
        }
    }

    @Test func theInfoLineIsTheInfoLineOfTheApp() throws {
        let requests = [
            DumpedRequest(id: "r1", kind: .http, method: "GET", target: "/checkout", started: Self.started, status: 200, duration: 0.184, dumpCount: 3, queryCount: 24, logCount: 2, jobCount: 2),
            DumpedRequest(id: "r2", kind: .http, method: "GET", target: "/api/orders", started: Self.started, status: 200, duration: 0.061, queryCount: 3, jobCount: 1),
            DumpedRequest(id: "r3", kind: .command, target: "php artisan import:products", started: Self.started, exitCode: 0, duration: 3.2, dumpCount: 4),
            DumpedRequest(id: "j1", kind: .job, target: "App\\Jobs\\SendOrderMail", started: Self.started, duration: 0.22, queryCount: 4, job: JobRun(system: .laravel, name: "App\\Jobs\\SendOrderMail", queue: "default", connection: "redis", outcome: .done)),
            DumpedRequest(id: "j2", kind: .job, target: "App\\Jobs\\SyncStock", started: Self.started, duration: 1.4, logCount: 1, job: JobRun(system: .laravel, name: "App\\Jobs\\SyncStock", attempt: 3, maxTries: 3, outcome: .failed)),
            DumpedRequest(id: "j3", kind: .job, target: "App\\Jobs\\Retry", started: Self.started, duration: 65.2, job: JobRun(system: .laravel, name: "App\\Jobs\\Retry", outcome: .released)),
            DumpedRequest(id: "j4", kind: .job, target: "woocommerce_cleanup_draft_orders", started: Self.started, dumpCount: 1, job: JobRun(system: .action, name: "woocommerce_cleanup_draft_orders")),
            DumpedRequest(id: "j5", kind: .job, target: "wp_scheduled_delete", started: Self.started, duration: 0.3, job: JobRun(system: .cron, name: "wp_scheduled_delete", outcome: .failed)),
            DumpedRequest(id: "j6", kind: .job, target: "App\\Jobs\\Import", started: Self.started, job: JobRun(system: .laravel, name: "App\\Jobs\\Import", attempt: 2, outcome: .failed)),
            DumpedRequest(id: "h1", kind: .http, method: "GET", target: "/rates", started: Self.started, status: 200, duration: 1.9, logCount: 3, httpCount: 1),
            DumpedRequest(id: "h2", kind: .http, method: "GET", target: "/rates", started: Self.started, status: 200, duration: 1.9, queryCount: 2, logCount: 3, httpCount: 5),
        ]
        let context = try page()

        for request in requests {
            #expect(try run("summary(value)", with: request, in: context) == DumpEntryText.summary(of: request, locale: Self.english))
            #expect(try run("String(jobStatusText(value))", with: request, in: context) == DumpEntryText.jobStatus(of: request, locale: Self.english) ?? "null")
            #expect(try run("displayMethod(value)", with: request, in: context) == request.displayMethod)
            #expect(try run("String(statusText(value))", with: request, in: context) == request.statusText ?? "null")
        }

        #expect(try run("summary(value)", with: requests[0], in: context) == "3 dumps · 24 queries · 200 · 184 ms")
        #expect(try run("summary(value)", with: requests[4], in: context) == "try 3 of 3 · 1 log line · 1.4 s")
        #expect(try run("presentKinds(value).join()", with: requests[0], in: context) == "dump,query,log,job")
    }

    @Test func theTagOfALogLineOrAJobRowHasTheToneOfTheApp() throws {
        let levels = ["emergency", "alert", "critical", "error", "ERROR", "warning", "notice", "info", "debug", "deprecated"]
        let logs = levels.map { level in CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .log, label: level, text: "Message.") }
        let phpErrors = ["PHP error", "PHP fatal error", "PHP warning"].map { detail in CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .log, label: "notice", text: "Message.", detail: detail) }
        let jobs = ["queued", "sync", "scheduled", "failed"].map { label in CaughtDump(requestID: "r1", seq: 1, time: Self.started, kind: .job, label: label, text: "App\\Jobs\\SendOrderMail", milliseconds: 12) }
        let names: [DumpTagTone: String] = [.error: "red", .warning: "warning", .accent: "accent", .neutral: "gray"]
        let context = try page()

        for entry in logs + phpErrors + jobs {
            #expect(try run("tone(value)", with: entry, in: context) == names[DumpEntryText.tone(of: entry)])
            #expect(try run("ranInRequest(value)", with: entry, in: context) == String(entry.ranInRequest))
        }

        #expect(DumpEntryText.tone(of: jobs[3]) == .error)
        #expect(jobs[3].ranInRequest)

        #expect(try run("droppedText(value)", with: 1204, in: context) == DumpEntryText.droppedQueries(1204))
        #expect(try run("droppedCallsText(value)", with: 12, in: context) == DumpEntryText.droppedCalls(12))
        #expect(try run("droppedCallsText(value)", with: 1, in: context) == DumpEntryText.droppedCalls(1))
        #expect(try run("nPlusOneHint(5, false)", with: 0, in: context) == DumpEntryText.nPlusOneNote(count: 5, isLaravel: false))
    }

    @Test func aBlockHasTheTitleAndTheMessageOfTheApp() throws {
        let blocks = [
            DumpBlock(host: "shop.test", reason: .varDumperFormat, file: "/w/shop/.env"),
            DumpBlock(host: "fix.shop.test", reason: .varDumperFormat),
            DumpBlock(host: "blog.test", reason: .userIni, file: "/w/blog/.user.ini"),
            DumpBlock(host: "blog.test", reason: .userIni),
            DumpBlock(host: "blog.test", reason: .savequeries, file: "/w/blog/wp-config.php"),
            DumpBlock(host: "blog.test", reason: .savequeries),
        ]
        let context = try page()

        for block in blocks {
            #expect(try run("[blockTitle(value), blockMessage(value)].join('|')", with: block, in: context) == "\(block.title)|\(block.message)")
        }
    }

    @Test(arguments: [
        DumpSettings(catchDumps: true, catchLogs: true),
        DumpSettings(catchDumps: false, catchLogs: true, pageMode: .automatic, commands: true),
        DumpSettings(catchDumps: false, catchQueries: true, catchLogs: false, catchJobs: false, pageMode: .automatic, commands: true),
        DumpSettings(catchDumps: false, catchQueries: false, catchLogs: false, catchJobs: true, pageMode: .automatic, commands: true),
        DumpSettings(catchDumps: false, catchQueries: false, catchLogs: false, catchJobs: false, pageMode: .automatic, commands: true),
        DumpSettings(catchHTTP: true),
    ])
    func aBlockShowsOnlyWhileAKindThatItStopsIsOn(settings: DumpSettings) throws {
        let context = try page()

        for reason in [DumpBlock.Reason.varDumperFormat, .savequeries, .userIni] {
            let block = DumpBlock(host: "shop.test", reason: reason)
            let shown = try run("blockIsShown(value.block, value.settings)", with: ["block": AnyEncodable(block), "settings": AnyEncodable(settings)], in: context)

            #expect(shown == String(block.isShown(for: settings)), "\(reason)")
        }
    }

    @Test func theContextOfALogLineCopiesAsTheTextOfTheApp() throws {
        let tree = DumpNode(kind: .array, count: 5, children: [
            DumpNode(kind: .string, key: "note", value: "Leave it", cut: 12),
            DumpNode(kind: .object, key: "exception", className: "App\\Exceptions\\InvoiceMissing", ref: 412, cut: 2, children: [
                DumpNode(kind: .string, key: "message", access: .protected, value: "No invoice."),
                DumpNode(kind: .array, key: "trace", access: .private, count: 0),
                DumpNode(kind: .array, key: "lines", access: .dynamic, count: 3, cut: -1),
            ]),
            DumpNode(kind: .object, key: "0", index: true, className: "App\\Models\\Order", ref: 7, refersTo: 7),
            DumpNode(kind: .resource, key: "file", className: "stream", ref: 12),
            DumpNode(kind: .null, key: "coupon"),
        ])
        let context = try page()

        #expect(try run("treeText(value).join('\\n')", with: tree, in: context) == DumpEntryText.text(of: tree))
    }

    @Test(arguments: [
        #"{"type":"payment_intent.succeeded","id":"evt_1Q","data":{"object":{"amount":2450,"items":[1,2]}}}"#,
        #"{"note":"a {b}, [c]: \"d\" \\","n":1.0}"#,
        #"{"a":{ },"b":[]}"#,
        "{}",
        "[]",
        "1.0",
        #" [ 1 , "é😀" ] "#,
        #"{"a":1}{"b":2}"#,
        #"{"a":"#,
        "<p>\r\none\n</p>\r\n",
    ])
    func theIndentOfTheJSONOfABodyIsTheIndentOfTheApp(_ text: String) throws {
        let context = try page()

        #expect(try run("String(indentJSON(value))", with: text, in: context) == LinkRequestText.indentedJSON(text) ?? "null")
        #expect(try run("shownBody(value)", with: text, in: context) == LinkRequestText.shownBody(text))
    }

    @Test(arguments: [0, 1, 999, 1000, 1049, 1050, 1250, 12_000, 99_949, 999_999, 3_400_000, 3_250_000])
    func theSizeOfABodyIsTheSizeOfTheApp(bytes: Int) throws {
        #expect(try run("sizeText(value, 'en-US')", with: bytes, in: try page()) == LinkRequestText.size(bytes, locale: Self.english))
    }

    @Test func theNoteOfABodyIsTheNoteOfTheApp() throws {
        let context = try page()
        let cases: [(body: String?, bytes: Int?, cut: Bool)] = [("{}", 200_000, true), ("{}", 2, false), (nil, 3_200_000, true), (nil, 12_000, false), (nil, nil, false), ("", 0, false)]

        for (body, bytes, cut) in cases {
            let value = LinkNoteInput(body: body, bytes: bytes, cut: cut)

            #expect(try run("String(bodyNote(value.body, value.bytes, value.cut, 'en-US'))", with: value, in: context) == LinkRequestText.bodyNote(body: body, bytes: bytes, cut: cut, locale: Self.english) ?? "null")
        }
    }

    @Test func theTabsOfARequestOfALinkAreTheTabsOfTheApp() throws {
        let context = try page()
        let link = PublicLinkRequest(host: "shop.test", visitor: nil, size: 34, contentType: "application/json")
        let names: [DumpEntryTab: String] = [.dumps: "dump", .queries: "query", .httpCalls: "http", .logs: "log", .jobs: "job"]
        let requests = [
            DumpedRequest(id: "l1", kind: .http, method: "POST", target: "/webhooks", started: Self.started, dumpCount: 1, publicLink: link),
            DumpedRequest(id: "l2", kind: .http, method: "POST", target: "/webhooks", started: Self.started, publicLink: link),
            DumpedRequest(id: "l3", kind: .http, method: "POST", target: "/webhooks", started: Self.started, queryCount: 2, publicLink: link),
            DumpedRequest(id: "r1", kind: .http, method: "GET", target: "/", started: Self.started, dumpCount: 1),
            DumpedRequest(id: "r2", kind: .http, method: "GET", target: "/", started: Self.started, dumpCount: 1, queryCount: 2),
            DumpedRequest(id: "r3", kind: .http, method: "GET", target: "/", started: Self.started, queryCount: 2, logCount: 1, httpCount: 5),
        ]

        for request in requests {
            #expect(try run("requestTabs(value).join()", with: request, in: context) == DumpEntryTab.tabs(of: request).compactMap { names[$0] }.joined(separator: ","))
        }

        #expect(try run("linkFilterLabel('shop.test', 2)", with: 0, in: context) == LinkRequestText.filterLabel(host: "shop.test", linkCount: 2))
    }
}

private struct LinkNoteInput: Encodable {
    let body: String?
    let bytes: Int?
    let cut: Bool

    enum CodingKeys: String, CodingKey {
        case body
        case bytes
        case cut
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(body, forKey: .body)
        try container.encode(bytes, forKey: .bytes)
        try container.encode(cut, forKey: .cut)
    }
}

// Two values of other types in one JSON object for the page.
private struct AnyEncodable: Encodable {
    let value: any Encodable

    init(_ value: any Encodable) {
        self.value = value
    }

    func encode(to encoder: any Encoder) throws {
        try value.encode(to: encoder)
    }
}
