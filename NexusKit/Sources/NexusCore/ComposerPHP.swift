import Foundation

// A version constraint of Composer, for example ^8.2, ~8.4.0, >=8.1 <8.4 or 8.2.* (decision 22 of
// group 12). || separates the choices. A space or a comma separates the parts of one choice. A
// bare version such as 8.2 allows only that version, as in Composer.
struct ComposerConstraint: Sendable, Equatable {
    private struct Bound: Sendable, Equatable {
        let operation: String
        let version: [Int]

        func allows(_ other: [Int]) -> Bool {
            let order = ComposerConstraint.compare(other, version)

            switch operation {
            case ">=": return order >= 0
            case ">": return order > 0
            case "<=": return order <= 0
            case "<": return order < 0
            case "!=": return order != 0
            default: return order == 0
            }
        }
    }

    private static let operations = [">=", "<=", "<>", "!=", "==", ">", "<", "="]

    private let choices: [[Bound]]

    init?(_ text: String) {
        var choices: [[Bound]] = []

        for choice in text.replacingOccurrences(of: "||", with: "|").split(separator: "|") {
            guard let bounds = Self.bounds(ofChoice: String(choice)) else {
                return nil
            }

            choices.append(bounds)
        }

        guard !choices.isEmpty else {
            return nil
        }

        self.choices = choices
    }

    func allows(_ version: String) -> Bool {
        guard let numbers = Self.numbers(in: version) else {
            return false
        }

        return choices.contains { bounds in bounds.allSatisfy { $0.allows(numbers) } }
    }

    // 8.1 - 8.3 allows each version of 8.3. A full version after the hyphen is the last version
    // that it allows.
    private static func bounds(ofChoice choice: String) -> [Bound]? {
        let text = choice.trimmingCharacters(in: .whitespaces)
        let range = text.components(separatedBy: " - ")

        if range.count == 2 {
            guard let low = numbers(in: range[0]), let high = numbers(in: range[1]) else {
                return nil
            }

            let upper = high.count < 3 ? Bound(operation: "<", version: raised(high, at: high.count - 1)) : Bound(operation: "<=", version: high)
            return [Bound(operation: ">=", version: low), upper]
        }

        var parts: [String] = []

        for word in text.split(whereSeparator: { $0 == " " || $0 == "," }) {
            if let last = parts.last, (operations + ["^", "~"]).contains(last) {
                parts[parts.count - 1] = last + word
            } else {
                parts.append(String(word))
            }
        }

        var bounds: [Bound] = []

        for part in parts {
            guard let partBounds = Self.bounds(ofPart: part) else {
                return nil
            }

            bounds += partBounds
        }

        return bounds
    }

    // ^8.2 allows each version before 9.0. ^0.3 allows each version before 0.4. ~8.2 allows each
    // version before 9.0. ~8.2.1 allows each version before 8.3. A stability flag such as @dev
    // does not count.
    private static func bounds(ofPart part: String) -> [Bound]? {
        let text = part.split(separator: "@").first.map(String.init) ?? part

        if ["*", "x", "X"].contains(text) {
            return []
        }

        if let operation = operations.first(where: { text.hasPrefix($0) }) {
            guard let version = numbers(in: String(text.dropFirst(operation.count))) else {
                return nil
            }

            let normalized = ["<>": "!=", "==": "="][operation] ?? operation
            return [Bound(operation: normalized, version: version)]
        }

        if text.hasPrefix("^") {
            guard let version = numbers(in: String(text.dropFirst())) else {
                return nil
            }

            let index = version.firstIndex { $0 != 0 } ?? version.count - 1
            return [Bound(operation: ">=", version: version), Bound(operation: "<", version: raised(version, at: index))]
        }

        if text.hasPrefix("~") {
            guard let version = numbers(in: String(text.dropFirst())) else {
                return nil
            }

            return [Bound(operation: ">=", version: version), Bound(operation: "<", version: raised(version, at: max(version.count - 2, 0)))]
        }

        let pieces = text.split(separator: ".")

        if let last = pieces.last, ["*", "x", "X"].contains(last) {
            guard let version = numbers(in: pieces.dropLast().joined(separator: ".")) else {
                return nil
            }

            return [Bound(operation: ">=", version: version), Bound(operation: "<", version: raised(version, at: version.count - 1))]
        }

        guard let version = numbers(in: text) else {
            return nil
        }

        return [Bound(operation: "=", version: version)]
    }

    // 8.6.0RC1 and 8.6.0-dev give 8.6.0. A v before the version does not count.
    static func numbers(in text: String) -> [Int]? {
        let digits = text.drop { $0 == "v" || $0 == "V" }.prefix { $0.isNumber || $0 == "." }
        let numbers = digits.split(separator: ".").compactMap { Int($0) }

        guard !numbers.isEmpty, numbers.count <= 4, numbers.count == digits.split(separator: ".").count else {
            return nil
        }

        return numbers
    }

    private static func raised(_ version: [Int], at index: Int) -> [Int] {
        version.prefix(index) + [version[index] + 1]
    }

    // A missing part counts as 0, so 8.4 is 8.4.0.
    static func compare(_ first: [Int], _ second: [Int]) -> Int {
        for index in 0..<max(first.count, second.count) {
            let left = index < first.count ? first[index] : 0
            let right = index < second.count ? second[index] : 0

            if left != right {
                return left < right ? -1 : 1
            }
        }

        return 0
    }
}

// The PHP that a Composer project allows (decision 22 of group 12). require.php of composer.json
// limits PHP. Each package in composer.lock can limit it too, for example a package that does not
// run on PHP 8.5 yet. config.platform.php is the PHP version that the lock file was made for.
public struct ComposerPHP: Sendable, Equatable {
    public struct Requirement: Sendable, Equatable {
        // composer.json, or a package in composer.lock.
        public let source: String
        public let constraint: String

        public var text: String {
            "\(source) asks for \(constraint)"
        }
    }

    public let requirements: [Requirement]
    public let platform: String?

    public static func read(from folder: URL) -> ComposerPHP? {
        projectFolder(from: folder).flatMap(read(project:))
    }

    // The folder of the nearest composer.json from the folder up to the root of its git checkout.
    // Without git, only the folder itself counts.
    public static func projectFolder(from folder: URL) -> URL? {
        let start = RealPath.of(folder)
        let top = ProjectFolder.gitRoot(from: start) ?? start
        var current = start

        while true {
            if FileManager.default.fileExists(atPath: (current as NSString).appendingPathComponent("composer.json")) {
                return URL(filePath: current, directoryHint: .isDirectory)
            }

            guard current != top, current != "/" else {
                return nil
            }

            current = (current as NSString).deletingLastPathComponent
        }
    }

    // A constraint that Nexus cannot read does not count.
    public static func read(project: URL) -> ComposerPHP? {
        let manifest = object(in: project.appending(path: "composer.json"))
        let lock = object(in: project.appending(path: "composer.lock"))
        var requirements: [Requirement] = []

        if let php = (manifest?["require"] as? [String: Any])?["php"] as? String {
            requirements.append(Requirement(source: "composer.json", constraint: php))
        } else if let php = (lock?["platform"] as? [String: Any])?["php"] as? String {
            requirements.append(Requirement(source: "composer.lock", constraint: php))
        }

        for key in ["packages", "packages-dev"] {
            for package in lock?[key] as? [[String: Any]] ?? [] {
                if let name = package["name"] as? String, let php = (package["require"] as? [String: Any])?["php"] as? String {
                    requirements.append(Requirement(source: "\(name) in composer.lock", constraint: php))
                }
            }
        }

        let configured = ((manifest?["config"] as? [String: Any])?["platform"] as? [String: Any])?["php"] as? String
        let platform = configured ?? (lock?["platform-overrides"] as? [String: Any])?["php"] as? String
        let readable = requirements.filter { ComposerConstraint($0.constraint) != nil }

        guard !readable.isEmpty || platform != nil else {
            return nil
        }

        return ComposerPHP(requirements: readable, platform: platform)
    }

    private static func object(in file: URL) -> [String: Any]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    public func allows(_ version: String) -> Bool {
        refusal(of: version) == nil
    }

    // The first requirement that does not allow the version.
    public func refusal(of version: String) -> Requirement? {
        requirements.first { ComposerConstraint($0.constraint)?.allows(version) == false }
    }

    // installed and offered hold the line and the version of each PHP, for example 8.4 and 8.4.28.
    // preferred is the PHP of a new site. The line of config.platform.php wins when it fits. Else
    // the preferred line wins when it fits. Else the newest installed line that fits wins. Without
    // a line that fits, the site keeps the preferred line.
    public func choose(installed: [PHPVersion], offered: [PHPVersion], preferred: String) -> PHPChoice {
        let fitting = installed.filter { allows($0.version) }.sorted { VersionLine.isOlder($1.line, than: $0.line) }
        let refusal = installed.first { $0.line == preferred }.flatMap { refusal(of: $0.version) }
        let reason = (refusal ?? requirements.first)?.text ?? platform.map { "composer.json sets PHP \($0)" } ?? ""

        if let platform, let line = Self.line(of: platform), fitting.contains(where: { $0.line == line }) {
            return PHPChoice(line: line, reason: "composer.json sets PHP \(platform)", refusal: refusal, fit: .installed)
        }

        if fitting.contains(where: { $0.line == preferred }) {
            return PHPChoice(line: preferred, reason: reason, refusal: nil, fit: .installed)
        }

        if let newest = fitting.first {
            return PHPChoice(line: newest.line, reason: reason, refusal: refusal, fit: .installed)
        }

        let installable = offered.filter { version in allows(version.version) && !installed.contains { $0.line == version.line } }

        if let line = VersionLine.newest(installable.map(\.line)) {
            return PHPChoice(line: preferred, reason: reason, refusal: refusal, fit: .afterInstall(line))
        }

        return PHPChoice(line: preferred, reason: reason, refusal: refusal, fit: .none)
    }

    private static func line(of version: String) -> String? {
        ComposerConstraint.numbers(in: version).map { numbers in numbers.prefix(2).map(String.init).joined(separator: ".") }
    }
}

public struct PHPVersion: Sendable, Equatable {
    public let line: String
    public let version: String

    public init(line: String, version: String) {
        self.line = line
        self.version = version
    }
}

public struct PHPChoice: Sendable, Equatable {
    public enum Fit: Sendable, Equatable {
        case installed
        // Only this PHP line fits, and it is not installed.
        case afterInstall(String)
        // No PHP of Nexus fits.
        case none
    }

    public let line: String
    // For example: composer.json asks for ~8.4.0.
    public let reason: String
    // The requirement that does not allow the preferred line.
    public let refusal: ComposerPHP.Requirement?
    public let fit: Fit
}
