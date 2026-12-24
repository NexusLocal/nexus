import Foundation

struct SQLToken: Equatable {
    enum Kind: Equatable {
        case word
        // A name between backticks.
        case name
        // A text between double quotes. It is a name with the sql_mode ANSI_QUOTES.
        case doubleQuoted
        case string
        case number
        case symbol(UInt8)
    }

    let kind: Kind
    let range: Range<Int>
}

// One statement of a dump without its delimiter, and its words. The marks /*!50013 and */ are no
// words, because the server runs what is between them.
struct SQLStatement {
    let bytes: [UInt8]
    let delimiter: [UInt8]
    let tokens: [SQLToken]

    init(_ bytes: [UInt8], delimiter: [UInt8] = [Byte.semicolon], readsBackslashAsText: Bool = false) {
        self.bytes = bytes
        self.delimiter = delimiter
        tokens = Self.tokens(in: bytes, readsBackslashAsText: readsBackslashAsText)
    }

    var isEmpty: Bool { tokens.isEmpty }

    // The body of a procedure, a trigger or an event can hold each word. So the words of such a
    // statement tell nothing about the connection of the load.
    var hasNormalDelimiter: Bool { delimiter == [Byte.semicolon] }

    var text: String { String(decoding: bytes, as: UTF8.self) }

    // The start of the statement for a message.
    var excerpt: String {
        let start = String(decoding: bytes.prefix(60), as: UTF8.self)
        return start.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // The word in capitals, or nil for another kind of token.
    func word(_ index: Int) -> String? {
        guard tokens.indices.contains(index), tokens[index].kind == .word else {
            return nil
        }

        return String(decoding: bytes[tokens[index].range], as: UTF8.self).uppercased()
    }

    func isSymbol(_ index: Int, _ symbol: UInt8) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .symbol(symbol)
    }

    func identifier(_ index: Int) -> String? {
        guard tokens.indices.contains(index) else {
            return nil
        }

        return Self.identifier(bytes[tokens[index].range], kind: tokens[index].kind)
    }

    static func identifier(_ raw: ArraySlice<UInt8>, kind: SQLToken.Kind) -> String? {
        let text = String(decoding: raw, as: UTF8.self)

        switch kind {
        case .word, .number: return text
        case .name: return String(text.dropFirst().dropLast()).replacing("``", with: "`")
        case .doubleQuoted: return String(text.dropFirst().dropLast()).replacing("\"\"", with: "\"")
        case .string, .symbol: return nil
        }
    }

    func contains(anyOf words: Set<String>) -> String? {
        for index in tokens.indices {
            if let word = word(index), words.contains(word) {
                return word
            }
        }

        return nil
    }

    // The index of the token after these words in a row, from the start of the statement.
    func start(with words: String...) -> Int? {
        for (index, expected) in words.enumerated() where word(index) != expected {
            return nil
        }

        return words.count
    }

    func skipping(_ words: [String], from index: Int) -> Int {
        for (offset, expected) in words.enumerated() where word(index + offset) != expected {
            return index
        }

        return index + words.count
    }

    private static func tokens(in bytes: [UInt8], readsBackslashAsText: Bool) -> [SQLToken] {
        bytes.withUnsafeBufferPointer { buffer in
            let scanner = SQLScanner(bytes: buffer, readsBackslashAsText: readsBackslashAsText, isWholeRest: true)
            var tokens: [SQLToken] = []
            var index = 0

            while index < buffer.count {
                let byte = buffer[index]

                if Byte.isSpace(byte) {
                    index += 1
                    continue
                }

                if let end = scanner.versionMark(at: index) {
                    index = end
                    continue
                }

                if byte == Byte.star, index + 1 < buffer.count, buffer[index + 1] == Byte.slash {
                    index += 2
                    continue
                }

                if case .ends(let end) = scanner.comment(at: index) {
                    index = end
                    continue
                }

                let start = index
                let kind: SQLToken.Kind

                switch byte {
                case Byte.quote:
                    kind = .string
                    index = scanner.endOfQuoted(at: index) ?? buffer.count
                case Byte.doubleQuote:
                    kind = .doubleQuoted
                    index = scanner.endOfQuoted(at: index) ?? buffer.count
                case Byte.backtick:
                    kind = .name
                    index = scanner.endOfQuoted(at: index) ?? buffer.count
                case _ where Byte.isName(byte):
                    var isNumber = true

                    while index < buffer.count, Byte.isName(buffer[index]) {
                        isNumber = isNumber && Byte.isDigit(buffer[index])
                        index += 1
                    }

                    kind = isNumber ? .number : .word
                default:
                    kind = .symbol(byte)
                    index += 1
                }

                tokens.append(SQLToken(kind: kind, range: start..<index))
            }

            return tokens
        }
    }
}

public enum SQLName {
    public static func quoted(_ name: String) -> String {
        "`\(name.replacing("`", with: "``"))`"
    }

    // A text for MySQL and MariaDB with a backslash as an escape.
    public static func string(_ value: String) -> String {
        "'\(value.replacing("\\", with: "\\\\").replacing("'", with: "''"))'"
    }
}
