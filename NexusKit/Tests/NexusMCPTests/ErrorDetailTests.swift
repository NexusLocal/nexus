import Foundation
import NexusCore
import Testing
@testable import NexusMCP

struct ErrorDetailTests {
    private let file = URL(filePath: "/tmp/laravel.log")

    private static let viewError = """
    [2026-12-11 20:00:00] local.ERROR: Undefined variable $user (View: /w/shop/resources/views/login.blade.php) {"userId":7,"exception":"[object] (Illuminate\\\\View\\\\ViewException(code: 0): Undefined variable $user (View: /w/shop/resources/views/login.blade.php) at /w/shop/storage/framework/views/abc.php:12)
    [stacktrace]
    #0 /w/shop/vendor/laravel/framework/src/Illuminate/View/Engines/PhpEngine.php(60): handleViewException()
    #1 /w/shop/app/Http/Controllers/LoginController.php(20): view()
    #2 /w/shop/vendor/laravel/framework/src/Illuminate/Foundation/Http/Kernel.php(200): Illuminate\\\\Foundation\\\\Http\\\\Kernel->handle()
    #3 {main}

    [previous exception] [object] (ErrorException(code: 0): Undefined variable $user at /w/shop/storage/framework/views/abc.php:12)
    [stacktrace]
    #0 /w/shop/storage/framework/views/abc.php(12): handleError()
    #1 {main}
    "} {"agent_peer":"claude-2","workspace":"fix","trace_id":"t-1"}
    """

    private func laravelError(at seconds: TimeInterval, message: String = "Oops", origin: ErrorOrigin? = .web) -> SiteError {
        var error = SiteError(source: "laravel", time: nil, level: "ERROR", message: message, file: file, date: Date(timeIntervalSince1970: seconds))
        error.origin = origin
        return error
    }

    private func failedRequest(at seconds: TimeInterval, path: String = "/login") -> SiteError {
        var error = SiteError(source: "request", time: nil, level: "500", message: "GET \(path) gave status 500", file: file, date: Date(timeIntervalSince1970: seconds))
        error.request = ErrorRequest(method: "GET", path: path, status: 500)
        return error
    }

    @Test func anErrorKeepsTheChainOfItsExceptionsAndTheContextOfItsLogRecord() throws {
        let error = try #require(ErrorReader.laravelErrors(text: Self.viewError, file: file, timeZone: .gmt).first)

        #expect(error.message == "Undefined variable $user (View: /w/shop/resources/views/login.blade.php)")
        #expect(error.exceptionMessage == nil)
        #expect(error.exceptionClass == "Illuminate\\View\\ViewException")
        #expect(error.at == "/w/shop/storage/framework/views/abc.php:12")
        #expect(error.trace?.count == 4)
        #expect(error.trace?.last == "#3 {main}")
        #expect(error.previous == [PreviousException(exceptionClass: "ErrorException", message: "Undefined variable $user", at: "/w/shop/storage/framework/views/abc.php:12", trace: ["#0 /w/shop/storage/framework/views/abc.php(12): handleError()", "#1 {main}"])])
        #expect(error.context == ["userId": .int(7), "agent_peer": .string("claude-2"), "workspace": .string("fix"), "trace_id": .string("t-1")])
        #expect(error.origin == .web)
    }

    @Test func theShortFormAlsoShortensThePathsOfThePreviousExceptions() throws {
        let error = try #require(ErrorReader.laravelErrors(text: Self.viewError, file: file, timeZone: .gmt).first).relative(to: "/w/shop")

        #expect(error.at == "storage/framework/views/abc.php:12")
        #expect(error.trace == ["#0 vendor/laravel/framework/src/Illuminate/View/Engines/PhpEngine.php(60): handleViewException()", "#1 app/Http/Controllers/LoginController.php(20): view()", "#3 {main}", "1 more frames left out, most of them in vendor/"])
        #expect(error.previous?.first?.at == "storage/framework/views/abc.php:12")
        #expect(error.previous?.first?.trace == ["#0 storage/framework/views/abc.php(12): handleError()", "#1 {main}"])
        #expect(error.context?["workspace"] == .string("fix"))
    }

    @Test func aLogCallWithItsOwnTextKeepsTheMessageOfItsException() throws {
        let text = """
        [2026-12-11 20:00:00] local.ERROR: Payment failed {"order":7,"exception":"[object] (RuntimeException(code: 0): Card declined at /w/shop/app/Pay.php:40)
        [stacktrace]
        #0 {main}
        "}
        """
        let error = try #require(ErrorReader.laravelErrors(text: text, file: file, timeZone: .gmt).first)

        #expect(error.message == "Payment failed")
        #expect(error.exceptionClass == "RuntimeException")
        #expect(error.exceptionMessage == "Card declined")
        #expect(error.relative(to: "/w/shop").at == "app/Pay.php:40")
        #expect(error.context == ["order": .int(7)])
    }

    @Test func anEntryWithoutATextBeforeItsContextKeepsItsFirstLine() throws {
        let text = "[2026-12-11 20:00:00] local.ERROR:  {\"order\":7}"
        let error = try #require(ErrorReader.laravelErrors(text: text, file: file, timeZone: .gmt).first)

        #expect(error.message == "{\"order\":7}")
    }

    @Test func aCaughtTextWithPartsThatLaravelReplacesMatchesByTheTextAroundThem() {
        let line = CaughtLogLine(date: Date(timeIntervalSince1970: 100), text: "User {id} failed for {email}", kind: .command, target: "php artisan users:check")

        let errors = ErrorReader.withCaught([
            laravelError(at: 100, message: "User 5 failed for a@shop.test", origin: .command),
            laravelError(at: 100, message: "User 5 passed for a@shop.test", origin: .command),
        ], lines: [line, CaughtLogLine(date: Date(timeIntervalSince1970: 100), text: "{message}", kind: .job, target: "App\\Jobs\\Any")])

        #expect(errors.map(\.command) == ["php artisan users:check", nil])
        #expect(errors.map(\.job) == [nil, nil])
        #expect(ErrorReader.fixedParts(ofCaught: String(repeating: "x", count: 118) + "{order}") == [String(repeating: "x", count: 118)])
    }

    @Test func aLogLineWithoutAnExceptionKeepsItsContextAndHasNoChain() throws {
        let text = "[2026-12-11 20:00:00] production.CRITICAL: The disk is full {\"disk\":\"/data\",\"free\":0}"
        let error = try #require(ErrorReader.laravelErrors(text: text, file: file, timeZone: .gmt).first)

        #expect(error.message == "The disk is full")
        #expect(error.exceptionClass == nil)
        #expect(error.previous == nil)
        #expect(error.trace == nil)
        #expect(error.context == ["disk": .string("/data"), "free": .int(0)])
    }

    @Test(arguments: [
        ("#5 /w/vendor/x.php(1): Illuminate\\\\Queue\\\\Worker->process()", ErrorOrigin.job),
        ("#5 /w/vendor/x.php(1): Illuminate\\\\Foundation\\\\Console\\\\Kernel->handle()", ErrorOrigin.command),
        ("#5 /w/vendor/x.php(1): Illuminate\\\\Foundation\\\\Http\\\\Kernel->handle()", ErrorOrigin.web),
    ])
    func theFramesOfLaravelTellWhatRan(frame: String, origin: ErrorOrigin) {
        #expect(ErrorReader.origin(of: frame) == origin)
        #expect(ErrorReader.origin(of: "#0 /w/app/Foo.php(1): bar()") == nil)
    }

    @Test(arguments: ["Illuminate\\\\Queue\\\\CallQueuedHandler->call()", "Illuminate\\\\Foundation\\\\Console\\\\Kernel->call()"])
    func aWebRequestThatRunsAJobOrACommandItselfStaysAWebRequest(inner: String) {
        let frames = "#3 /w/vendor/x.php(1): \(inner)\n#9 /w/vendor/y.php(1): Illuminate\\\\Foundation\\\\Http\\\\Kernel->handle()"

        #expect(ErrorReader.origin(of: frames) == .web)
    }

    @Test func aLongContextStopsAtItsLimitAndSaysHowManyValuesItLeftOut() throws {
        let ids = (1...40).map(String.init).joined(separator: ",")
        let texts = (1...12).map { number in "\"text\(number)\":\"\(String(repeating: "x", count: 500))\"" }.joined(separator: ",")
        let text = "[2026-12-11 20:00:00] local.ERROR: Import failed {\"trace_id\":\"t-1\",\"ids\":[\(ids)],\(texts)}"
        let context = try #require(ErrorReader.laravelErrors(text: text, file: file, timeZone: .gmt).first?.context)

        #expect(ErrorReader.contextLength == 4000)
        #expect(context["trace_id"] == .string("t-1"))
        #expect(context["ids"]?.array?.count == 31)
        #expect(context["ids"]?.array?.last == .string("10 more values left out"))
        #expect(context["text8"] == .string(String(repeating: "x", count: 500)))
        #expect(context["text9"] == nil)
        #expect(context["values left out"] == .int(4))
    }

    @Test func onlyTheNewestErrorsOfALogTextGetTheirDetail() {
        let text = (1...3).map { number in "[2026-12-11 20:00:0\(number)] local.ERROR: Error \(number)" }.joined(separator: "\n")

        let errors = ErrorReader.laravelErrors(text: text, file: file, timeZone: .gmt, limit: 2)

        #expect(errors.map(\.message) == ["Error 2", "Error 3"])
    }

    @Test func theFailedRequestOfTheSameMomentGoesIntoTheError() {
        let errors = ErrorReader.withRequests([laravelError(at: 100), failedRequest(at: 101), failedRequest(at: 200, path: "/other")])

        #expect(errors.count == 2)
        #expect(errors[0].request == ErrorRequest(method: "GET", path: "/login", status: 500))
        #expect(errors[1].message == "GET /other gave status 500")
    }

    @Test func anErrorTakesNoFailedRequestWhenTheTimeFitsMoreThanOnePair() {
        let twoErrors = ErrorReader.withRequests([laravelError(at: 100), laravelError(at: 101), failedRequest(at: 101)])
        let twoRequests = ErrorReader.withRequests([laravelError(at: 100), failedRequest(at: 100), failedRequest(at: 103, path: "/export")])

        #expect(twoErrors.count == 3)
        #expect(twoErrors.map { $0.request?.path } == [nil, nil, "/login"])
        #expect(twoRequests.count == 3)
        #expect(twoRequests[0].request == nil)
    }

    @Test func aCaughtLineBelongsToTheErrorOfItsOwnSecond() {
        let lines = [
            CaughtLogLine(date: Date(timeIntervalSince1970: 101.9), text: "Payment failed", kind: .http, method: "POST", url: "https://shop.test/pay/1", target: "/pay/1"),
            CaughtLogLine(date: Date(timeIntervalSince1970: 102.9), text: "Payment failed", kind: .http, method: "POST", url: "https://shop.test/pay/2", target: "/pay/2"),
        ]
        let newestFirst = [laravelError(at: 102, message: "Payment failed"), laravelError(at: 101, message: "Payment failed")]

        let errors = ErrorReader.withCaught(newestFirst, lines: lines)

        #expect(errors.map { $0.request?.path } == ["/pay/2", "/pay/1"])
    }

    @Test func aCaughtTextThatEndsWithJSONMatchesTheMessageBeforeIt() {
        let line = CaughtLogLine(date: Date(timeIntervalSince1970: 100.2), text: "Stripe answered: {\"error\":\"card_declined\"}", kind: .job, target: "App\\Jobs\\Charge")

        let errors = ErrorReader.withCaught([laravelError(at: 100, message: "Stripe answered:", origin: .job)], lines: [line])

        #expect(errors[0].job == "App\\Jobs\\Charge")
    }

    @Test func anErrorOfACommandOrAJobTakesNoRequest() {
        let errors = ErrorReader.withRequests([laravelError(at: 100, origin: .command), laravelError(at: 100, origin: .job), failedRequest(at: 100)])

        #expect(errors.count == 3)
        #expect(errors[0].request == nil)
        #expect(errors[1].request == nil)
    }

    @Test func theHooksGiveTheRouteTheCommandAndTheJob() {
        let date = Date(timeIntervalSince1970: 100)
        let lines = [
            CaughtLogLine(date: date, text: "Web failed", kind: .http, method: "POST", url: "https://fix.shop.test/orders/7?x=1", target: "/orders/7?x=1", route: "orders.update"),
            CaughtLogLine(date: date, text: "Command failed", kind: .command, target: "php artisan orders:import --all"),
            CaughtLogLine(date: date, text: "Job failed", kind: .job, target: "App\\Jobs\\SendInvoice"),
            CaughtLogLine(date: Date(timeIntervalSince1970: 500), text: "Web failed", kind: .http, method: "GET", url: "https://fix.shop.test/late", target: "/late"),
        ]
        let errors = ErrorReader.withRequests(ErrorReader.withCaught([
            laravelError(at: 101, message: "Web failed {\"exception\":\"[object] (X"),
            laravelError(at: 100, message: "Command failed", origin: .command),
            laravelError(at: 99, message: "Job failed", origin: .job),
            laravelError(at: 100, message: "Another message"),
            failedRequest(at: 101, path: "/orders/7?x=1"),
            failedRequest(at: 101, path: "/login"),
        ], lines: lines))

        #expect(errors.count == 4)
        #expect(errors[0].request == ErrorRequest(method: "POST", path: "/orders/7?x=1", status: 500, url: "https://fix.shop.test/orders/7?x=1", route: "orders.update"))
        #expect(errors[1].command == "php artisan orders:import --all")
        #expect(errors[2].job == "App\\Jobs\\SendInvoice")
        #expect(errors[3].request == ErrorRequest(method: "GET", path: "/login", status: 500))
        #expect(errors[3].command == nil)
    }

    @Test func aLogLineWithoutTheFramesOfAWebRequestTakesNoFailedRequest() {
        let errors = ErrorReader.withRequests([laravelError(at: 100, origin: nil), failedRequest(at: 100)])

        #expect(errors.count == 2)
        #expect(errors[0].request == nil)
        #expect(errors[1].message == "GET /login gave status 500")
    }

    @Test func twoErrorsWithTheSameMessageInTheSameSecondKeepTheOrderOfTheirCaughtLines() {
        let lines = [
            CaughtLogLine(date: Date(timeIntervalSince1970: 100.6), text: "Payment failed", kind: .http, method: "POST", url: "https://shop.test/pay/2", target: "/pay/2"),
            CaughtLogLine(date: Date(timeIntervalSince1970: 100.1), text: "Payment failed", kind: .http, method: "POST", url: "https://shop.test/pay/1", target: "/pay/1"),
        ]
        let newestFirst = [laravelError(at: 100, message: "Payment failed"), laravelError(at: 100, message: "Payment failed")]

        let errors = ErrorReader.withCaught(newestFirst, lines: lines)

        #expect(errors[1].request?.path == "/pay/1")
        #expect(errors[0].request?.path == "/pay/2")
    }

    @Test func anErrorWithoutItsCaughtLineDoesNotTakeTheLineOfTheNextError() {
        let lines = [
            CaughtLogLine(date: Date(timeIntervalSince1970: 102.2), text: "Sync failed", kind: .command, target: "php artisan sync --run 3"),
            CaughtLogLine(date: Date(timeIntervalSince1970: 101.2), text: "Sync failed", kind: .command, target: "php artisan sync --run 2"),
        ]
        let newestFirst = [102, 101, 100].map { seconds in laravelError(at: seconds, message: "Sync failed", origin: .command) }

        let errors = ErrorReader.withCaught(newestFirst, lines: lines)

        #expect(errors.map(\.command) == ["php artisan sync --run 3", "php artisan sync --run 2", nil])
    }

    @Test func aCaughtTextWithMoreLinesMatchesByItsFirstLine() {
        let lines = [CaughtLogLine(date: Date(timeIntervalSince1970: 100), text: "Import failed \nfor 3 rows\nof orders.csv", kind: .job, target: "App\\Jobs\\ImportOrders")]

        let errors = ErrorReader.withCaught([laravelError(at: 100, message: "Import failed", origin: .job)], lines: lines)

        #expect(errors[0].job == "App\\Jobs\\ImportOrders")
    }

    @Test func thePathOfACaughtRequestStaysAsTheAccessLogWritesIt() {
        let url = "https://shop.test/orders?ids[]=1|2&q=a%20b"
        let lines = [CaughtLogLine(date: Date(timeIntervalSince1970: 100), text: "Oops", kind: .http, method: "GET", url: url, target: "/orders")]

        let errors = ErrorReader.withRequests(ErrorReader.withCaught([laravelError(at: 100), failedRequest(at: 100, path: "/orders?ids[]=1|2&q=a%20b")], lines: lines))

        #expect(ErrorReader.path(ofURL: url) == "/orders?ids[]=1|2&q=a%20b")
        #expect(ErrorReader.path(ofURL: "shop.test") == nil)
        #expect(errors.count == 1)
        #expect(errors[0].request == ErrorRequest(method: "GET", path: "/orders?ids[]=1|2&q=a%20b", status: 500, url: url, route: nil))
    }

    @Test func theNoteNamesTheSwitchOnlyForALaravelErrorWithoutCaughtLogLines() {
        let laravel = laravelError(at: 100)
        let request = failedRequest(at: 100)

        #expect(NexusToolbox.errorsNote([], host: "shop.test", catchesLogs: false) == "Nexus finds no errors of shop.test in its logs. read_log gives the full logs.")
        #expect(NexusToolbox.errorsNote([laravel], host: "shop.test", catchesLogs: false) == NexusToolbox.logSwitchNote)
        #expect(NexusToolbox.errorsNote([laravel], host: "shop.test", catchesLogs: true) == nil)
        #expect(NexusToolbox.errorsNote([laravel], host: "shop.test", catchesLogs: nil) == nil)
        #expect(NexusToolbox.errorsNote([request], host: "shop.test", catchesLogs: false) == nil)
    }

    @Test func theJSONHasTheNewFieldsAndReadsBack() throws {
        var error = try #require(ErrorReader.laravelErrors(text: Self.viewError, file: file, timeZone: .gmt).first)
        error.request = ErrorRequest(method: "GET", path: "/login", status: 500, url: nil, route: "login")
        let data = try JSONEncoder().encode(error)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        let decoded = try JSONDecoder().decode(SiteError.self, from: data)

        #expect(json["class"]?.text == "Illuminate\\View\\ViewException")
        #expect(json["previous"]?.array?.first?["class"]?.text == "ErrorException")
        #expect(json["request"]?["route"]?.text == "login")
        #expect(json["context"]?["trace_id"]?.text == "t-1")
        #expect(decoded.previous == error.previous)
        #expect(decoded.context == error.context)
        #expect(decoded.request == error.request)
    }
}
