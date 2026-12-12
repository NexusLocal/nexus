import Foundation
import NexusCore
import NexusMCP
import Testing
@testable import NexusCommands

struct ErrorsCommandTests {
    @Test func anErrorShowsItsChainWhatRanAndItsContext() throws {
        let json = """
        {"source":"laravel","time":"2026-12-11 20:00:00","level":"ERROR","message":"Undefined variable $user","trace":["#0 app/Http/Controllers/LoginController.php(20): view()"],"file":"/w/shop/storage/logs/laravel.log","class":"Illuminate\\\\View\\\\ViewException","at":"storage/framework/views/abc.php:12","previous":[{"class":"ErrorException","message":"Undefined variable $user","at":"storage/framework/views/abc.php:12","trace":["#0 storage/framework/views/abc.php(12): handleError()"]}],"context":{"workspace":"fix","agent_peer":"claude-2"},"request":{"method":"GET","path":"/login","status":500,"url":"https://fix.shop.test/login","route":"login"}}
        """
        let error = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))

        #expect(Errors.lines(of: error) == [
            "2026-12-11 20:00:00  laravel  ERROR",
            "  Illuminate\\View\\ViewException Undefined variable $user at storage/framework/views/abc.php:12",
            "    #0 app/Http/Controllers/LoginController.php(20): view()",
            "  Previous: ErrorException Undefined variable $user at storage/framework/views/abc.php:12",
            "    #0 storage/framework/views/abc.php(12): handleError()",
            "  Request: GET https://fix.shop.test/login, status 500, route login",
            "  Context: {\"agent_peer\":\"claude-2\",\"workspace\":\"fix\"}",
        ])
    }

    @Test func anExceptionWithAnotherMessageThanTheLogLineGetsALineOfItsOwn() throws {
        let error = try JSONDecoder().decode(JSONValue.self, from: Data(##"{"source":"laravel","message":"Payment failed","file":"/l","class":"RuntimeException","exceptionMessage":"Card declined","at":"app/Pay.php:40","trace":["#0 {main}"]}"##.utf8))

        #expect(Errors.lines(of: error) == ["laravel", "  Payment failed", "  RuntimeException Card declined at app/Pay.php:40", "    #0 {main}"])
    }

    @Test func aFailedRequestWithoutAnErrorShowsOneTime() throws {
        let request = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"source":"request","level":"502","message":"GET /export gave status 502","file":"/l","request":{"method":"GET","path":"/export","status":502}}"#.utf8))

        #expect(Errors.lines(of: request) == ["request  502", "  GET /export gave status 502"])
    }

    @Test func aCommandAndAJobShowInTheirOwnLine() throws {
        let command = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"source":"laravel","message":"Oops","file":"/l","command":"php artisan orders:import"}"#.utf8))
        let job = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"source":"laravel","message":"Oops","file":"/l","job":"App\\Jobs\\SendInvoice"}"#.utf8))

        #expect(Errors.lines(of: command) == ["laravel", "  Oops", "  Command: php artisan orders:import"])
        #expect(Errors.lines(of: job) == ["laravel", "  Oops", "  Job: App\\Jobs\\SendInvoice"])
    }
}
