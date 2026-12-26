import Foundation

// The constants of a wp-config.php that belong to the live server. With them a copy does not open, or it
// writes to a folder that this Mac does not have. WordPress or its plugin has a default for each of them.
// Nexus does not touch another constant, because a plugin can need it.
public enum ServerConstants {
    public struct Value: Sendable, Equatable {
        public let name: String
        // Empty for false, and nil for another value that is not a text.
        public let text: String?

        public init(name: String, text: String?) {
            self.name = name
            self.text = text
        }
    }

    public struct Change: Sendable, Equatable {
        public let name: String
        // PHP code for the value on this Mac. nil removes the constant.
        public let code: String?
    }

    // The value on this Mac, in PHP code. {url} is the URL of the site.
    private static let localCode = [
        "WP_CACHE": "false",
        "COOKIE_DOMAIN": "false",
        "WP_CONTENT_DIR": "__DIR__ . '/wp-content'",
        "WP_CONTENT_URL": "'{url}/wp-content'",
        "WP_PLUGIN_DIR": "__DIR__ . '/wp-content/plugins'",
        "WP_PLUGIN_URL": "'{url}/wp-content/plugins'",
        "WPMU_PLUGIN_DIR": "__DIR__ . '/wp-content/mu-plugins'",
        "WPMU_PLUGIN_URL": "'{url}/wp-content/mu-plugins'",
        "WP_LANG_DIR": "__DIR__ . '/wp-content/languages'",
        "WP_TEMP_DIR": "sys_get_temp_dir()",
        "WPCACHEHOME": "__DIR__ . '/wp-content/plugins/wp-super-cache/'",
    ]
    private static let folders = ["WP_CONTENT_DIR", "WP_PLUGIN_DIR", "WPMU_PLUGIN_DIR", "WP_LANG_DIR", "WP_TEMP_DIR", "WPCACHEHOME"]
    // The URL goes with the folder.
    private static let urls = ["WP_CONTENT_DIR": "WP_CONTENT_URL", "WP_PLUGIN_DIR": "WP_PLUGIN_URL", "WPMU_PLUGIN_DIR": "WPMU_PLUGIN_URL"]

    // The answer of wp config list --format=json. PHP can write a warning before it.
    public static func values(in output: String) -> [Value]? {
        for line in output.split(whereSeparator: \.isNewline).reversed() where line.hasPrefix("[") {
            if let rows = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [[String: Any]] {
                return rows.filter { $0["type"] as? String == "constant" }.compactMap { row in
                    (row["name"] as? String).map { Value(name: $0, text: row["value"] as? String ?? (row["value"] as? Bool == false ? "" : nil)) }
                }
            }
        }

        return nil
    }

    // exists tells if this Mac has a path.
    public static func changes(_ values: [Value], config: String, url: String, exists: (String) -> Bool) -> [Change] {
        let names = Set(values.map(\.name))
        var changed: [String] = []

        for value in values {
            if ["WP_CACHE", "COOKIE_DOMAIN"].contains(value.name), value.text != "" {
                changed.append(value.name)
            }

            guard folders.contains(value.name), let text = value.text, text.hasPrefix("/"), !exists(text) else {
                continue
            }

            changed += [value.name] + [urls[value.name]].compactMap { $0 }.filter(names.contains)
        }

        return changed.map { name in
            Change(name: name, code: isUsed(name, in: config) ? localCode[name]?.replacingOccurrences(of: "{url}", with: url) : nil)
        }
    }

    // PHP stops when a line reads a constant that is gone. In define() and defined() the name has quotes. A
    // name in a comment also counts, and the constant then gets a value that does no harm.
    static func isUsed(_ name: String, in config: String) -> Bool {
        config.range(of: "(?<![A-Za-z0-9_'\"$])\(name)(?![A-Za-z0-9_'\"])|constant\\(\\s*['\"]\(name)['\"]", options: .regularExpression) != nil
    }

    public static func message(_ changes: [Change]) -> String {
        let removed = changes.filter { $0.code == nil }.map(\.name)
        let changed = changes.filter { $0.code != nil }.map(\.name)
        let work = [
            removed.isEmpty ? nil : "removed \(EnglishList.joined(removed)) from wp-config.php",
            changed.isEmpty ? nil : "gave \(EnglishList.joined(changed)) \(removed.isEmpty ? "in wp-config.php " : "")a value for this Mac",
        ].compactMap { $0 }

        return "Nexus \(work.joined(separator: " and ")), because \(changes.count == 1 ? "the old value is" : "the old values are") only for the live server."
    }
}
