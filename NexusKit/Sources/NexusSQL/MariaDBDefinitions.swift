import Foundation

// MySQL does not know some definitions of MariaDB: the uca1400 collations, the uuid and inet types, a
// function as a default without brackets, and the Aria engine with its options. The rows never come
// here, so a text with such a word stays as it is.
enum MariaDBDefinitions {
    private struct Rule {
        let pattern: NSRegularExpression
        let replacement: String
        let changesEach: Bool

        init(_ pattern: String, _ replacement: String, changesEach: Bool = false) {
            // Each pattern is a constant of this file.
            self.pattern = try! NSRegularExpression(pattern: pattern)
            self.replacement = replacement
            self.changesEach = changesEach
        }

        func applied(to line: String) -> String {
            let whole = NSRange(line.startIndex..., in: line)

            guard !changesEach else {
                return pattern.stringByReplacingMatches(in: line, range: whole, withTemplate: replacement)
            }

            guard let first = pattern.firstMatch(in: line, range: whole) else {
                return line
            }

            return pattern.stringByReplacingMatches(in: line, range: first.range, withTemplate: replacement)
        }
    }

    private static let rulesOfEachStatement = [
        Rule(#"([a-z0-9]+)_uca1400_[a-z0-9_]+"#, "$1_unicode_ci", changesEach: true),
        Rule(#"uca1400_[a-z0-9_]+"#, "utf8mb4_unicode_ci", changesEach: true),
        // The standard sql_mode of MariaDB has this mode. The dump sets the sql_mode of each trigger
        // and routine, and MySQL 8 refuses the mode.
        Rule(#",NO_AUTO_CREATE_USER"#, "", changesEach: true),
        Rule(#"NO_AUTO_CREATE_USER,?"#, "", changesEach: true),
    ]

    private static let textTypes = "json|tinytext|text|mediumtext|longtext|tinyblob|blob|mediumblob|longblob"

    private static let rulesOfTables = [
        Rule(#"^(  `[^`]+` )uuid"#, "$1char(36)"),
        Rule(#"^(  `[^`]+` )inet[46]"#, "$1varchar(45)"),
        // MariaDB keeps JSON as text with a check. MySQL gives a check a name from the table, and a
        // long table name makes that name too long. The real JSON type needs no check. A table with
        // the collation utf8mb4_bin shows no character set on the column.
        Rule(#"^(  `[^`]+` )longtext( CHARACTER SET utf8mb4)?( COLLATE utf8mb4_bin)?(.*) CHECK \(json_valid\(`[^`]+`\)\)"#, "$1json$4"),
        // MySQL needs brackets around each default that is a function, except the time functions. A
        // text or JSON column needs them around a literal value too.
        Rule(#" DEFAULT ([a-z_0-9]+\(([^()]|\(([^()]|\([^()]*\))*\))*\))"#, " DEFAULT ($1)"),
        Rule(#" DEFAULT \(((current_timestamp|now|localtime|localtimestamp)\([0-9]*\))\)"#, " DEFAULT $1", changesEach: true),
        Rule("^(  `[^`]+` (?:\(textTypes)).*?) DEFAULT ('(?:[^']|'')*')", "$1 DEFAULT ($2)"),
        // MariaDB gives the first check without a name in each table the name CONSTRAINT_1. MySQL needs
        // a name that is unique in the database, and it makes one for a check without a name.
        Rule(#"^  CONSTRAINT `CONSTRAINT_[0-9]+` CHECK "#, "  CHECK "),
        Rule(#"ENGINE=Aria"#, "ENGINE=InnoDB"),
        Rule(#" (PAGE_CHECKSUM|TRANSACTIONAL)=[01]"#, "", changesEach: true),
        Rule(#" ROW_FORMAT=PAGE"#, ""),
    ]

    static func forMySQL(_ sql: [UInt8]) -> [UInt8] {
        guard let text = String(validating: sql, as: UTF8.self) else {
            return sql
        }

        let start = text.drop { $0.isWhitespace }.prefix(12).uppercased()
        let isTable = start.hasPrefix("CREATE TABLE") || start.hasPrefix("ALTER TABLE")

        guard isTable || text.contains("uca1400") || text.contains("NO_AUTO_CREATE_USER") else {
            return sql
        }

        let rules = rulesOfEachStatement + (isTable ? rulesOfTables : [])
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            rules.reduce(String(line)) { $1.applied(to: $0) }
        }

        return Array(lines.joined(separator: "\n").utf8)
    }
}
