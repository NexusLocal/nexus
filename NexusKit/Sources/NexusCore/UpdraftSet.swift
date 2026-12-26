import Foundation

// One file of a backup of UpdraftPlus, for example
// backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-uploads2.zip. The time is the time of the site, and the 12
// characters after the name of the site are the same for each file of one backup.
public struct UpdraftFile: Sendable, Equatable {
    static let archives = ["plugins", "themes", "uploads", "mu-plugins", "others"]

    public let name: String
    public let time: String
    public let site: String
    public let backup: String
    public let part: String
    // nil for the first file of a part.
    public let number: Int?
    public let isEncrypted: Bool

    public init?(name: String) {
        guard let match = name.wholeMatch(of: Self.pattern) else {
            return nil
        }

        self.name = name
        time = String(match.output.1)
        site = String(match.output.2)
        backup = match.output.3.lowercased()
        part = match.output.4.lowercased()
        number = Int(match.output.5)
        isEncrypted = match.output.6.lowercased().hasSuffix("crypt")
    }

    // A number after db is another database that the user added, and not a part.
    public var isDatabase: Bool {
        part == "db" && number == nil && !name.lowercased().hasSuffix(".zip")
    }

    public var isArchive: Bool {
        Self.archives.contains(part) && name.lowercased().hasSuffix(".zip")
    }

    // A browser adds (1) to the name of a second download.
    var nameWithoutCopyNumber: String {
        name.replacingOccurrences(of: #" \([0-9]+\)(?=\.)"#, with: "", options: .regularExpression)
    }

    nonisolated(unsafe) private static let pattern = /backup_([0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4})_(.*)_([0-9a-f]{12})-([a-z][a-z\-]*)([0-9]*)(?: \([0-9]+\))?\.(zip|gz|gz\.crypt)/.ignoresCase()
}

// The files of one backup of UpdraftPlus.
public struct UpdraftSet: Sendable, Equatable {
    public let files: [UpdraftFile]

    // The newest first. names are the names of the files in one folder.
    public static func sets(in names: [String]) -> [UpdraftSet] {
        let all = Set(names)
        let files = names.compactMap(UpdraftFile.init).filter { $0.name == $0.nameWithoutCopyNumber || !all.contains($0.nameWithoutCopyNumber) }

        return Dictionary(grouping: files, by: \.backup).values
            .map { UpdraftSet(files: $0.sorted(by: inOrder)) }
            .sorted { $0.time == $1.time ? $0.files[0].name < $1.files[0].name : $0.time > $1.time }
    }

    // A site can also have files of UpdraftPlus at its root. Then it is a site and not a backup.
    public static func isBackupFolder(_ names: [String]) -> Bool {
        names.contains { UpdraftFile(name: $0) != nil } && !names.contains("wp-content")
    }

    // The backup of the chosen file, or the newest complete one of the folder.
    public static func choose(from names: [String], chosen: String?) -> (set: UpdraftSet, others: Int)? {
        let sets = sets(in: names)
        let set: UpdraftSet?

        if let chosen {
            set = UpdraftFile(name: chosen).flatMap { file in sets.first { $0.files[0].backup == file.backup } }
        } else {
            set = sets.first { $0.problem == nil } ?? sets.first
        }

        return set.map { ($0, sets.count - 1) }
    }

    // A paid version adds changed files to a backup later. A later file wins, so it goes last.
    private static func inOrder(_ first: UpdraftFile, _ second: UpdraftFile) -> Bool {
        let a = (first.time, first.part, first.number ?? 1)
        let b = (second.time, second.part, second.number ?? 1)
        return a < b
    }

    public var time: String {
        files.map(\.time).max() ?? ""
    }

    public var database: UpdraftFile? {
        files.last(where: \.isDatabase)
    }

    public var archives: [UpdraftFile] {
        files.filter(\.isArchive)
    }

    // The files that the import reads.
    public var used: [UpdraftFile] {
        archives + [database].compactMap { $0 }
    }

    public var date: Date? {
        let numbers = time.split(separator: "-").compactMap { Int($0) }

        guard numbers.count == 4 else {
            return nil
        }

        return Calendar(identifier: .gregorian).date(from: DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: numbers[3] / 100, minute: numbers[3] % 100))
    }

    // For example "Plugins, themes, uploads and others".
    public var parts: String {
        EnglishList.joined(UpdraftFile.archives.filter { part in archives.contains { $0.part == part } }).firstLetterUppercased
    }

    public var suggestedName: String {
        BackupName.suggested(for: files[0].site)
    }

    // The name of the first missing file between two others. UpdraftPlus numbers the files of one part
    // without a gap, so a missing last file does not show.
    public var missingFile: String? {
        for (part, files) in Dictionary(grouping: archives, by: \.part).sorted(by: { $0.key < $1.key }) {
            let numbers = Set(files.map { $0.number ?? 1 })

            guard let last = numbers.max(), let gap = (1...last).first(where: { !numbers.contains($0) }), let file = files.last else {
                continue
            }

            return "backup_\(file.time)_\(file.site)_\(file.backup)-\(part)\(gap == 1 ? "" : String(gap)).zip"
        }

        return nil
    }

    public var problem: String? {
        if let missingFile {
            return "\(missingFile) is missing. Download it from UpdraftPlus, and put it in the same folder."
        }

        if database == nil {
            let day = date.map { " of \($0.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "en_GB"))))" } ?? ""
            return "The backup\(day) has no database. Download the file that ends in -db.gz too, and put it in the same folder."
        }

        if archives.isEmpty {
            return "This backup has no files of the site. Download the plugins, themes, uploads and others too, and put them in the same folder."
        }

        return nil
    }

    public static let zipOfFiles = "This zip holds the files of an UpdraftPlus backup. Unpack it, and choose the folder."
    public static let network = "This is a backup of a WordPress network. Nexus cannot import a network from UpdraftPlus yet, because the backup has no wp-config.php."
}

// The first lines of the database file of UpdraftPlus.
public struct UpdraftHeader: Sendable, Equatable {
    public let wordPressVersion: String?
    public let home: String?
    public let siteURL: String?
    public let prefix: String?
    public let isNetwork: Bool

    public init(_ text: String) {
        let lines = text.split(whereSeparator: \.isNewline).prefix { !$0.hasPrefix("CREATE TABLE ") }

        func value(_ name: String) -> String? {
            lines.first { $0.hasPrefix("# \(name): ") }.map { $0.dropFirst(name.count + 4).trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }

        wordPressVersion = value("WordPress Version")?.split(whereSeparator: { $0 == "," || $0 == " " }).first.map(String.init)
        home = value("Home URL")
        siteURL = value("Backup of")
        prefix = value("Table prefix")
        isNetwork = lines.contains { $0.hasPrefix("# Site info: multisite=1") }
    }
}
