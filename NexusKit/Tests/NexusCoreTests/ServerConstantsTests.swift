import Foundation
import Testing
@testable import NexusCore

struct ServerConstantsTests {
    private func changes(_ values: [(String, String?)], config: String = "", existing: Set<String> = []) -> [ServerConstants.Change] {
        ServerConstants.changes(values.map { ServerConstants.Value(name: $0.0, text: $0.1) }, config: config, url: "https://shop.test") { existing.contains($0) }
    }

    @Test func theAnswerOfWPCLIGivesOnlyTheConstants() {
        let output = """
            Deprecated: something is old
            [{"name":"table_prefix","value":"wp_","type":"variable"},{"name":"WP_CACHE","value":true,"type":"constant"},{"name":"COOKIE_DOMAIN","value":false,"type":"constant"},{"name":"WPCACHEHOME","value":"\\/home\\/foo\\/","type":"constant"}]
            """

        #expect(ServerConstants.values(in: output) == [.init(name: "WP_CACHE", text: nil), .init(name: "COOKIE_DOMAIN", text: ""), .init(name: "WPCACHEHOME", text: "/home/foo/")])
        #expect(ServerConstants.values(in: "Error: no wp-config.php") == nil)
    }

    @Test func theCacheAndTheDomainOfTheCookiesGo() {
        #expect(changes([("WP_CACHE", nil), ("COOKIE_DOMAIN", "www.shop.example"), ("WP_DEBUG", nil)]) == [.init(name: "WP_CACHE", code: nil), .init(name: "COOKIE_DOMAIN", code: nil)])
        #expect(changes([("COOKIE_DOMAIN", ""), ("WP_CACHE", "")]) == [])
    }

    @Test func aFolderOfTheLiveServerGoesWithItsURL() {
        let values: [(String, String?)] = [("WP_CONTENT_DIR", "/home/shop/content"), ("WP_CONTENT_URL", "https://shop.example/content"), ("WP_PLUGIN_DIR", "/home/shop/plugins"), ("WPCACHEHOME", "/home/shop/cache/")]

        #expect(changes(values).map(\.name) == ["WP_CONTENT_DIR", "WP_CONTENT_URL", "WP_PLUGIN_DIR", "WPCACHEHOME"])
        #expect(changes(values).allSatisfy { $0.code == nil })
        #expect(changes(Array(values.prefix(2)), existing: ["/home/shop/content"]) == [])
    }

    // A plugin can read a constant that Nexus does not know, and PHP stops when it is gone.
    @Test func anotherConstantStays() {
        #expect(changes([("AUTH_KEY", "/ab/cd$ef"), ("DB_PASSWORD", "/secret/x"), ("PATH_CURRENT_SITE", "/blog/"), ("COOKIEPATH", "/blog/"), ("SHOP_CACHE_DIR", "/home/shop/cache")]) == [])
    }

    @Test func aConstantThatTheFileReadsGetsAValueForThisMac() {
        let config = """
            define('WP_CONTENT_DIR', '/home/shop/content');
            define('WP_CONTENT_URL', 'https://shop.example/content');
            define('WP_CACHE', true); // the cache
            if (!defined('COOKIE_DOMAIN')) define("COOKIE_DOMAIN", "shop.example");
            define('WP_CACHE_KEY_SALT', 'x');
            ini_set('error_log', WP_CONTENT_DIR . '/debug.log');
            define('WP_PLUGIN_URL', constant( "WP_CONTENT_URL" ) . '/plugins');
            """

        #expect(changes([("WP_CONTENT_DIR", "/home/shop/content"), ("WP_CONTENT_URL", "https://shop.example/content"), ("WP_CACHE", nil), ("COOKIE_DOMAIN", "shop.example")], config: config) == [
            .init(name: "WP_CONTENT_DIR", code: "__DIR__ . '/wp-content'"),
            .init(name: "WP_CONTENT_URL", code: "'https://shop.test/wp-content'"),
            .init(name: "WP_CACHE", code: nil),
            .init(name: "COOKIE_DOMAIN", code: nil),
        ])
    }

    @Test func theMessageNamesEachConstant() {
        let removed = ServerConstants.Change(name: "WP_CACHE", code: nil)
        let changed = ServerConstants.Change(name: "WP_CONTENT_DIR", code: "x")

        #expect(ServerConstants.message([removed]) == "Nexus removed WP_CACHE from wp-config.php, because the old value is only for the live server.")
        #expect(ServerConstants.message([changed]) == "Nexus gave WP_CONTENT_DIR in wp-config.php a value for this Mac, because the old value is only for the live server.")
        #expect(ServerConstants.message([removed, changed]) == "Nexus removed WP_CACHE from wp-config.php and gave WP_CONTENT_DIR a value for this Mac, because the old values are only for the live server.")
    }
}
