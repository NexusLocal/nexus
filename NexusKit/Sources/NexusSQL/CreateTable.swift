import Foundation

// A CREATE TABLE in the form of SHOW CREATE TABLE, without its indexes and foreign keys. The server
// makes an index of a large table many times faster after the rows than during them.
struct CreateTable: Equatable {
    let sql: [UInt8]
    let indexes: [String]
    let foreignKeys: [String]

    // Returns nil when the table must stay as it is: another form of the text, no primary key, a
    // primary key that does not start with the AUTO_INCREMENT column, or a table with a history.
    // INSERT IGNORE skips a row that a unique index already has. So that index must be there before the
    // rows.
    init?(_ statement: [UInt8], keepsUnique: Bool = false) {
        guard let text = String(validating: statement, as: UTF8.self), !text.contains("\r"), !text.contains("WITH SYSTEM VERSIONING") else {
            return nil
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard lines[0].contains("`"), let end = lines.firstIndex(where: { $0.hasPrefix(")") }), end > 1, lines[1..<end].allSatisfy({ $0.hasPrefix("  ") }) else {
            return nil
        }

        let parts = lines[1..<end]

        guard let primary = parts.first(where: { $0.hasPrefix("  PRIMARY KEY (") }) else {
            return nil
        }

        let counter = parts.first { $0.hasPrefix("  `") && Self.withoutTexts($0).contains(" AUTO_INCREMENT") }.flatMap(Self.name(atStartOf:))

        if let counter, !primary.hasPrefix("  PRIMARY KEY (\(counter)") {
            return nil
        }

        var kept: [String] = []
        var indexes: [String] = []
        var foreignKeys: [String] = []

        for part in parts {
            if Self.isIndex(part), !(keepsUnique && part.hasPrefix(Self.uniqueStart)) {
                indexes.append(Self.definition(part))
            } else if Self.isForeignKey(part) {
                foreignKeys.append(Self.definition(part))
            } else {
                kept.append(part)
            }
        }

        guard let last = kept.indices.last else {
            return nil
        }

        if kept[last].hasSuffix(",") {
            kept[last].removeLast()
        }

        sql = Array(([lines[0]] + kept + lines[end...]).joined(separator: "\n").utf8)
        self.indexes = indexes
        self.foreignKeys = foreignKeys
    }

    // The statements that make the indexes. A full text index and a spatial index each get a
    // statement of their own, because the server makes only one of them at a time.
    func indexStatements(table: String) -> [[UInt8]] {
        let alter = "ALTER TABLE \(SQLName.quoted(table)) "
        let ownStatement = indexes.filter { $0.hasPrefix("FULLTEXT ") || $0.hasPrefix("SPATIAL ") }
        let shared = indexes.filter { !ownStatement.contains($0) }
        let first = shared.isEmpty ? [] : [alter + shared.map { "ADD \($0)" }.joined(separator: ", ")]

        return (first + ownStatement.map { "\(alter)ADD \($0)" }).map { Array($0.utf8) }
    }

    var hasLateUnique: Bool {
        indexes.contains { $0.hasPrefix("UNIQUE ") }
    }

    private static let uniqueStart = "  UNIQUE KEY `"

    private static func isIndex(_ line: String) -> Bool {
        ["  KEY `", uniqueStart, "  FULLTEXT KEY `", "  SPATIAL KEY `"].contains { line.hasPrefix($0) }
    }

    private static func isForeignKey(_ line: String) -> Bool {
        guard line.hasPrefix("  CONSTRAINT `"), let name = name(atStartOf: String(line.dropFirst(11))) else {
            return false
        }

        return line.dropFirst(13 + name.count).hasPrefix(" FOREIGN KEY ")
    }

    private static func definition(_ line: String) -> String {
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.hasSuffix(",") ? String(text.dropLast()) : text
    }

    // The name with its backticks, from a line such as "  `id` int NOT NULL".
    private static func name(atStartOf line: String) -> String? {
        let bytes = Array(line.utf8.dropFirst(2))

        return bytes.withUnsafeBufferPointer { buffer in
            guard buffer.first == Byte.backtick, let end = SQLScanner(bytes: buffer, isWholeRest: true).endOfQuoted(at: 0) else {
                return nil
            }

            return String(decoding: buffer[..<end], as: UTF8.self)
        }
    }

    private static func withoutTexts(_ line: String) -> String {
        let statement = SQLStatement(Array(line.utf8))

        return " " + statement.tokens.compactMap { token in
            token.kind == .string ? nil : String(decoding: statement.bytes[token.range], as: UTF8.self)
        }.joined(separator: " ")
    }
}
