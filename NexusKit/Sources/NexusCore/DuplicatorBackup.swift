import Foundation

// The archive of Duplicator, a .zip or a .daf file. It has the site at its root and the folder
// dup-installer. In that folder, archive.txt describes the backup, and the dump is next to it. The
// places changed with the versions of the plugin (docs/research-more-backups.md).
public struct DuplicatorBackup: Sendable, Equatable {
    public let description: DuplicatorDescription
    public let dumps: [String]
    public let config: String?
    public let htaccess: String?
    public let hasCore: Bool

    public static let folder = "dup-installer"
    public static let installer = "This is the installer of Duplicator. Choose the archive, the file that ends in _archive.zip or _archive.daf."
    public static let oldVersion = "This backup is of an old version of Duplicator. Update Duplicator, and make a new backup."
    public static let onlyDatabase = "This backup has only the database. Make a full backup in Duplicator."
    public static let onlyFiles = "This backup has no database. Make a full backup in Duplicator."
    public static let earlierBackup = "This backup leaves out tables that are in an earlier backup. Make a full backup in Duplicator."
    public static let partOfNetwork = "This backup has only a part of a WordPress network. Make a backup of the whole network."
    public static let network = "This is a backup of a WordPress network. Nexus cannot import a network from Duplicator yet."
    public static let otherFolders = "This site keeps WordPress or wp-content in a folder of its own. Nexus cannot import that."
    public static let damaged = "The backup is damaged or not complete. Download it again."

    public enum Result: Sendable, Equatable {
        case found(DuplicatorBackup)
        case problem(String)
    }

    // The path of the description. nil when the archive is not one of Duplicator. A site that Duplicator
    // moved before can have the files of that move too. So the one of this archive comes first.
    public static func descriptionPath(in paths: some Sequence<String>, archive name: String) -> String? {
        let found = paths.filter { hash(of: $0) != nil }
        return found.first { isArchive(name, of: $0) } ?? found.min()
    }

    // The part that each name in the folder of Duplicator has, for example 6e4d1b7-26134041.
    static func hash(of descriptionPath: String) -> String? {
        let match = descriptionPath.wholeMatch(of: /dup-installer\/(?:dup_descriptors_([^\/]+)\/archive\.txt|dup-archive__([^\/]+)\.txt)/)
        return (match?.output.1 ?? match?.output.2).map(String.init)
    }

    // The hash has the first 7 characters of the hash in the name of the archive and the last 8 digits of its
    // time. For 6e4d1b7-26134041 the archive is shop_6e4d1b737619b13e7481_20261226134041_archive.zip.
    public static func isArchive(_ name: String, of descriptionPath: String) -> Bool {
        guard let match = hash(of: descriptionPath)?.wholeMatch(of: /([a-z0-9]{7})-([0-9]{8})/) else {
            return false
        }

        return name.lowercased().range(of: "_\(match.output.1)[a-z0-9]*_[0-9]{6}\(match.output.2)_", options: .regularExpression) != nil
    }

    // Before 1.3 the archive had no description.
    public static func isOld(_ paths: some Sequence<String>) -> Bool {
        paths.contains { $0 == "installer-backup.php" || $0.wholeMatch(of: /dup-database__[^\/]+\.sql/) != nil }
    }

    public static func isInstaller(_ name: String) -> Bool {
        name.lowercased().wholeMatch(of: /(.*_)?installer(-backup)?\.php(\.bak)?/) != nil
    }

    // 20261224_shop_1a2b3c4d5e6f7a8b9c0d_20261224031000_archive.zip has the name shop.
    public static func suggestedName(for path: String) -> String {
        let name = URL(filePath: path).lastPathComponent

        guard let match = name.lowercased().wholeMatch(of: /(?:[0-9]{8}_)?(.+?)(?:_[a-z0-9]{7,}_[0-9]{14})?(?:_archive)?(?: \([0-9]+\))?\.(?:zip|daf)/) else {
            return BackupName.suggested(for: path)
        }

        return BackupName.suggested(for: String(match.output.1))
    }

    public static func read(_ description: DuplicatorDescription, at descriptionPath: String, paths: Set<String>) -> Result {
        guard !description.hasOnlyDatabase else {
            return .problem(onlyDatabase)
        }

        guard !description.hasPartOfNetwork else {
            return .problem(partOfNetwork)
        }

        guard !description.isNetwork else {
            return .problem(network)
        }

        let hash = hash(of: descriptionPath) ?? ""
        let own = paths.filter { $0.contains("_\(hash)") }
        let inFolder = own.filter { $0.hasPrefix("\(folder)/") }
        let dumps: [String]

        if description.dumpFiles.isEmpty {
            dumps = inFolder.filter { $0.wholeMatch(of: /dup-installer\/(dup_descriptors_[^\/]+\/db_dumps\/[^\/]+|dup-database__[^\/]+)\.sql(\.gz)?/) != nil }.sorted()
        } else {
            let found = description.dumpFiles.map { file in inFolder.first { $0.hasSuffix("/db_dumps/\(file)") || $0.hasSuffix("/db_dumps/\(file).gz") } }

            guard !found.contains(nil) || found.allSatisfy({ $0 == nil }) else {
                return .problem(earlierBackup)
            }

            dumps = found.compactMap { $0 }
        }

        guard !dumps.isEmpty else {
            return .problem(onlyFiles)
        }

        let hasCore = paths.contains("wp-load.php")

        guard paths.contains(where: { $0.hasPrefix("wp-content/") }), hasCore || !paths.contains(where: { $0.wholeMatch(of: /[^\/]+\/wp-load\.php/) != nil }) else {
            return .problem(otherFolders)
        }

        func original(_ name: String, _ inRoot: Regex<Substring>) -> String? {
            inFolder.filter { $0.hasSuffix("/\(name)") && $0.contains("orig") }.min { $0.count < $1.count } ?? own.first { $0.wholeMatch(of: inRoot) != nil }
        }

        return .found(DuplicatorBackup(
            description: description,
            dumps: dumps,
            config: original("source_site_wpconfig", /dup-wp-config-arc__[^\/]+\.txt/),
            htaccess: original("source_site_htaccess", /\.htaccess__[^\/]+/),
            hasCore: hasCore
        ))
    }

    // The files of the plugin at the root of the site. A repository of the live site stays out too, as
    // in the import of a folder.
    public static func isLeftOut(_ rootItem: String) -> Bool {
        [folder, ".git", "__dup__archive__index.json"].contains(rootItem) || isInstaller(rootItem) || rootItem.hasPrefix("dup-wp-config-arc__") || rootItem.hasPrefix(".htaccess__")
    }
}

// The values of archive.txt that the import needs.
public struct DuplicatorDescription: Sendable, Equatable {
    public let wordPressVersion: String?
    public let prefix: String?
    public let home: String?
    public let siteURL: String?
    // The character set of the texts in the dump, because the dump does not name it.
    public let characterSet: String
    public let hasOnlyDatabase: Bool
    public let hasPartOfNetwork: Bool
    public let isNetwork: Bool
    public let dumpFiles: [String]
    public let hasTriggers: Bool

    public init?(_ json: Data) {
        guard let values = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            return nil
        }

        func text(_ value: Any?) -> String? {
            (value as? String).flatMap { $0.isEmpty ? nil : $0 }
        }

        func isOn(_ value: Any?) -> Bool {
            (value as? NSNumber)?.boolValue ?? (text(value).map { $0 != "0" } ?? false)
        }

        let database = values["dbInfo"] as? [String: Any]
        let wordPress = values["wpInfo"] as? [String: Any]
        let configs = wordPress?["configs"] as? [String: Any]
        let real = configs?["realValues"] as? [String: Any]
        let defines = configs?["defines"] as? [String: Any]
        let components = values["components"] as? [String] ?? []

        wordPressVersion = text(values["version_wp"])
        prefix = text(values["wp_tableprefix"])
        home = text(real?["homeUrl"]) ?? text(values["url_old"])
        siteURL = text(real?["siteUrl"]) ?? text(values["url_old"])
        characterSet = Self.connectionCharacterSet(text((defines?["DB_CHARSET"] as? [String: Any])?["value"]))
        hasOnlyDatabase = isOn(values["exportOnlyDB"]) || !components.isEmpty && Set(components).isSubset(of: ["package_component_db"])
        hasPartOfNetwork = isOn(values["mu_is_filtered"])
        isNetwork = isOn(values["mu_mode"]) || isOn(wordPress?["is_multisite"])
        dumpFiles = (database?["dumpFiles"] as? [Any] ?? []).compactMap { $0 as? String }
        hasTriggers = (database?["triggerList"] as? [Any])?.isEmpty == false || (database?["triggerList"] as? [String: Any])?.isEmpty == false
    }

    // WordPress uses utf8mb4 when its configuration says utf8.
    static func connectionCharacterSet(_ name: String?) -> String {
        let known: Set<String> = ["latin1", "latin2", "latin5", "latin7", "ascii", "cp1250", "cp1251", "cp1256", "cp1257", "greek", "hebrew", "koi8r", "koi8u"]
        let name = name?.lowercased() ?? ""
        return known.contains(name) ? name : "utf8mb4"
    }
}
