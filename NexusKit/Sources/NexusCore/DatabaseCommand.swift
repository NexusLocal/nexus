import Foundation

// A command that empties the database of a project or changes its tables. The php and the wp link save
// a restore point before it.
public struct DatabaseCommand: Codable, Sendable, Equatable {
    public enum Effect: String, Codable, Sendable {
        case empties
        case migrates
    }

    // For example php artisan migrate:fresh.
    public let name: String
    public let effect: Effect

    public init(name: String, effect: Effect) {
        self.name = name
        self.effect = effect
    }

    // The way to run a command without a restore point.
    public static let environmentKey = "NEXUS_RESTORE_POINT"

    public static func isOff(in environment: [String: String]) -> Bool {
        ["off", "0", "false", "no"].contains(environment[environmentKey]?.lowercased())
    }

    private static let artisan: [(name: String, effect: Effect)] = [
        ("migrate", .migrates),
        ("migrate:fresh", .empties),
        ("migrate:refresh", .empties),
        ("migrate:reset", .empties),
        ("db:wipe", .empties),
    ]
    private static let wpDatabase = ["reset", "clean", "drop", "import"]

    // nil for each other command, and for one that only shows its help or its SQL.
    public static func find(_ tool: ProjectTool, _ arguments: [String]) -> DatabaseCommand? {
        guard !arguments.contains(where: ["--help", "-h", "--pretend"].contains) else {
            return nil
        }

        switch tool {
        case .php:
            return artisanCommand(arguments)
        case .wp:
            return wpCommand(arguments)
        default:
            return nil
        }
    }

    // The arguments from artisan on. PHP can have options of its own before it.
    public static func artisanArguments(_ arguments: [String]) -> [String]? {
        guard let script = ToolArguments.phpScript(in: arguments), !script.isFolder, (script.path as NSString).lastPathComponent == "artisan", let index = arguments.firstIndex(of: script.path) else {
            return nil
        }

        return Array(arguments[index...])
    }

    private static func artisanCommand(_ arguments: [String]) -> DatabaseCommand? {
        guard var rest = artisanArguments(arguments)?.dropFirst() else {
            return nil
        }

        // An option before the name of the command. --env can have its value in the next argument.
        while let option = rest.first, option.hasPrefix("-") {
            rest = rest.dropFirst(option == "--env" ? 2 : 1)
        }

        guard let typed = rest.first else {
            return nil
        }

        let found = artisan.first { $0.name == typed } ?? artisan.first { isShort(typed, for: $0.name) }
        return found.map { DatabaseCommand(name: "php artisan \($0.name)", effect: $0.effect) }
    }

    // Artisan accepts each part of a name as a shorter text, for example mig:fresh. The word migrate
    // without a colon is a command by itself, so a shorter text of it can also be another command.
    private static func isShort(_ typed: String, for name: String) -> Bool {
        let parts = typed.split(separator: ":", omittingEmptySubsequences: false)
        let whole = name.split(separator: ":")

        return whole.count > 1 && parts.count == whole.count && zip(parts, whole).allSatisfy { !$0.isEmpty && $1.hasPrefix($0) }
    }

    // A site on another server has its own backups. WP-CLI reaches it with an alias, --ssh or --http.
    private static func wpCommand(_ arguments: [String]) -> DatabaseCommand? {
        let isRemote = arguments.first?.hasPrefix("@") == true || arguments.contains { $0.hasPrefix("--ssh") || $0.hasPrefix("--http") }
        let words = arguments.filter { !$0.hasPrefix("-") }

        guard !isRemote, words.count >= 2, words[0] == "db", wpDatabase.contains(words[1]) else {
            return nil
        }

        return DatabaseCommand(name: "wp db \(words[1])", effect: .empties)
    }
}
