import Foundation
import Testing
@testable import NexusCore

struct ServerConstantsTests {
    private func removed(_ values: [(String, String?)], existing: Set<String> = []) -> [String] {
        ServerConstants.toRemove(values.map { ServerConstants.Value(name: $0.0, text: $0.1) }) { existing.contains($0) }
    }

    @Test func theAnswerOfWPCLIGivesOnlyTheConstants() {
        let output = """
            Deprecated: something is old
            [{"name":"table_prefix","value":"wp_","type":"variable"},{"name":"WP_CACHE","value":true,"type":"constant"},{"name":"WPCACHEHOME","value":"\\/home\\/foo\\/","type":"constant"}]
            """

        #expect(ServerConstants.values(in: output) == [.init(name: "WP_CACHE", text: nil), .init(name: "WPCACHEHOME", text: "/home/foo/")])
        #expect(ServerConstants.values(in: "Error: no wp-config.php") == nil)
    }

    @Test func theCacheAndTheDomainOfTheCookiesGo() {
        #expect(removed([("WP_CACHE", nil), ("COOKIE_DOMAIN", "www.shop.example"), ("WP_DEBUG", nil)]) == ["WP_CACHE", "COOKIE_DOMAIN"])
        #expect(removed([("COOKIE_DOMAIN", "")]) == [])
    }

    @Test func aFolderOfTheLiveServerGoesWithItsURL() {
        #expect(removed([("WP_CONTENT_DIR", "/home/shop/content"), ("WP_CONTENT_URL", "https://shop.example/content"), ("WPCACHEHOME", "/home/shop/cache/"), ("WP_TEMP_DIR", "/home/shop/tmp")]) == ["WP_CONTENT_DIR", "WP_CONTENT_URL", "WPCACHEHOME", "WP_TEMP_DIR"])
        #expect(removed([("WP_CONTENT_DIR", "/Sites/shop/content"), ("WP_CONTENT_URL", "https://shop.example/content")], existing: ["/Sites/shop/content"]) == [])
    }

    // A key, a password, the path of a cookie and the path of a network can start with / too.
    @Test func aValueThatIsNoFolderStays() {
        #expect(removed([("AUTH_KEY", "/ab/cd$ef"), ("DB_PASSWORD", "/secret/x"), ("PATH_CURRENT_SITE", "/blog/"), ("COOKIEPATH", "/blog/"), ("SITECOOKIEPATH", "/"), ("ADMIN_COOKIE_PATH", "/wp-admin"), ("WP_LANG_DIR", "/"), ("UPLOADS_DIR", "wp-content/files")]) == [])
    }

    @Test func theMessageNamesEachConstant() {
        #expect(ServerConstants.message(["WP_CACHE"]) == "Nexus removed WP_CACHE from wp-config.php, because it is only for the live server.")
        #expect(ServerConstants.message(["WP_CACHE", "COOKIE_DOMAIN"]) == "Nexus removed WP_CACHE and COOKIE_DOMAIN from wp-config.php, because they are only for the live server.")
    }
}
