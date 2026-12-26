import Foundation

// The constants of a wp-config.php that belong to the live server. With them a copy does not open, or it
// writes to a folder that this Mac does not have.
public enum ServerConstants {
    public struct Value: Sendable, Equatable {
        public let name: String
        // nil when the value is not a text.
        public let text: String?

        public init(name: String, text: String?) {
            self.name = name
            self.text = text
        }
    }

    // A page cache and the domain of the cookies. The cache needs files of the live server.
    private static let always = ["WP_CACHE", "COOKIE_DOMAIN"]
    // The URL goes with the folder.
    private static let urls = ["WP_CONTENT_DIR": "WP_CONTENT_URL", "WP_PLUGIN_DIR": "WP_PLUGIN_URL", "WPMU_PLUGIN_DIR": "WPMU_PLUGIN_URL"]

    // The answer of wp config list --format=json. PHP can write a warning before it.
    public static func values(in output: String) -> [Value]? {
        for line in output.split(whereSeparator: \.isNewline).reversed() where line.hasPrefix("[") {
            if let rows = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [[String: Any]] {
                return rows.filter { $0["type"] as? String == "constant" }.compactMap { row in
                    (row["name"] as? String).map { Value(name: $0, text: row["value"] as? String) }
                }
            }
        }

        return nil
    }

    // The names of the constants that go. exists tells if this Mac has a path.
    public static func toRemove(_ values: [Value], exists: (String) -> Bool) -> [String] {
        let names = Set(values.map(\.name))
        var removed: [String] = []

        for value in values {
            guard !(always.contains(value.name) && value.text != "") else {
                removed.append(value.name)
                continue
            }

            guard let text = value.text, isPath(name: value.name), text.hasPrefix("/"), text.count > 1, !exists(text) else {
                continue
            }

            removed.append(value.name)

            if let url = urls[value.name], names.contains(url) {
                removed.append(url)
            }
        }

        return removed
    }

    // A key or a password can start with / too, and the path of a cookie is a part of a URL. So the name
    // must say that the value is a place on the disk.
    private static func isPath(name: String) -> Bool {
        !name.contains("COOKIE") && ["DIR", "PATH", "HOME", "FILE", "ROOT", "FOLDER", "BASE", "LOG"].contains(where: name.hasSuffix)
    }

    public static func message(_ names: [String]) -> String {
        "Nexus removed \(EnglishList.joined(names)) from wp-config.php, because \(names.count == 1 ? "it is" : "they are") only for the live server."
    }
}
