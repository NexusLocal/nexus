import Foundation

// Finds the parts of a dump of MySQL or MariaDB in the same way as their client: quotes, comments
// and the DELIMITER of that moment. A function gives nil when the bytes end before the answer is
// certain. The caller then reads more of the file and asks again.
struct SQLScanner {
    let bytes: UnsafeBufferPointer<UInt8>
    var delimiter: [UInt8] = [UInt8(ascii: ";")]
    // The sql_mode NO_BACKSLASH_ESCAPES. A backslash is then a normal character.
    var readsBackslashAsText = false
    // The file has no more bytes after these.
    var isWholeRest = false

    private var count: Int { bytes.count }

    // The index after the closing quote. Two quotes in a row are one quote of the text.
    func endOfQuoted(at start: Int) -> Int? {
        let quote = bytes[start]
        let hasEscapes = quote != Byte.backtick && !readsBackslashAsText
        var index = start + 1

        while index < count {
            let byte = bytes[index]

            if byte == quote {
                guard index + 1 < count else {
                    return isWholeRest ? count : nil
                }

                guard bytes[index + 1] == quote else {
                    return index + 1
                }

                index += 2
            } else if byte == Byte.backslash, hasEscapes {
                index += 2
            } else {
                index += 1
            }
        }

        return nil
    }

    enum Comment: Equatable {
        case none
        case ends(Int)
        case needsMore
    }

    // A comment that the server never sees. /*! and /*M! hold SQL, so they are no comment here.
    func comment(at start: Int) -> Comment {
        switch bytes[start] {
        case Byte.hash:
            return endOfLine(from: start)
        case Byte.minus:
            guard start + 1 < count else {
                return isWholeRest ? .none : .needsMore
            }

            guard bytes[start + 1] == Byte.minus else {
                return .none
            }

            guard start + 2 < count else {
                return isWholeRest ? .ends(count) : .needsMore
            }

            return Byte.isSpace(bytes[start + 2]) ? endOfLine(from: start) : .none
        case Byte.slash:
            guard start + 1 < count else {
                return isWholeRest ? .none : .needsMore
            }

            guard bytes[start + 1] == Byte.star else {
                return .none
            }

            guard start + 3 < count || isWholeRest else {
                return .needsMore
            }

            guard versionMark(at: start) == nil else {
                return .none
            }

            var index = start + 2

            while index + 1 < count {
                if bytes[index] == Byte.star, bytes[index + 1] == Byte.slash {
                    return .ends(index + 2)
                }

                index += 1
            }

            return .needsMore
        default:
            return .none
        }
    }

    // The index after /*!50013 or /*M!100401, or nil when no such mark starts here.
    func versionMark(at start: Int) -> Int? {
        guard start + 2 < count, bytes[start] == Byte.slash, bytes[start + 1] == Byte.star else {
            return nil
        }

        var index = start + 2

        if bytes[index] == UInt8(ascii: "M") {
            index += 1
        }

        guard index < count, bytes[index] == Byte.exclamation else {
            return nil
        }

        index += 1

        while index < count, Byte.isDigit(bytes[index]) {
            index += 1
        }

        return index
    }

    private func endOfLine(from start: Int) -> Comment {
        var index = start

        while index < count {
            if bytes[index] == Byte.newline {
                return .ends(index + 1)
            }

            index += 1
        }

        return isWholeRest ? .ends(count) : .needsMore
    }

    func isDelimiter(at index: Int) -> Bool {
        guard bytes[index] == delimiter[0], index + delimiter.count <= count else {
            return false
        }

        for offset in delimiter.indices where bytes[index + offset] != delimiter[offset] {
            return false
        }

        return true
    }

    // The index of the delimiter that ends the statement.
    func endOfStatement(from start: Int) -> Int? {
        let first = delimiter[0]
        var index = start

        while index < count {
            let byte = bytes[index]

            if byte == first {
                if isDelimiter(at: index) {
                    return index
                }

                guard index + delimiter.count <= count || isWholeRest else {
                    return nil
                }
            }

            switch byte {
            case Byte.quote, Byte.doubleQuote, Byte.backtick:
                guard let end = endOfQuoted(at: index) else {
                    return nil
                }

                index = end
            case Byte.hash, Byte.minus, Byte.slash:
                switch comment(at: index) {
                case .none: index += 1
                case .ends(let end): index = end
                case .needsMore: return nil
                }
            default:
                index += 1
            }
        }

        return nil
    }

    // The first line of a new mariadb-dump: /*M!999999\- enable the sandbox mode */. Only the client of
    // MariaDB knows it.
    static func isSandboxLine(_ bytes: some Collection<UInt8>) -> Bool {
        bytes.starts(with: "/*M!999999\\-".utf8) || bytes.starts(with: "/*!999999\\-".utf8)
    }

    // The index of the first byte that is neither space nor a comment.
    func endOfBlank(from start: Int) -> Int? {
        var index = start

        while index < count {
            if Byte.isSpace(bytes[index]) {
                index += 1
                continue
            }

            switch comment(at: index) {
            case .none: return index
            case .ends(let end): index = end
            case .needsMore: return nil
            }
        }

        return isWholeRest ? count : nil
    }
}

enum Byte {
    static let quote = UInt8(ascii: "'")
    static let doubleQuote = UInt8(ascii: "\"")
    static let backtick = UInt8(ascii: "`")
    static let backslash = UInt8(ascii: "\\")
    static let hash = UInt8(ascii: "#")
    static let minus = UInt8(ascii: "-")
    static let plus = UInt8(ascii: "+")
    static let slash = UInt8(ascii: "/")
    static let star = UInt8(ascii: "*")
    static let exclamation = UInt8(ascii: "!")
    static let newline = UInt8(ascii: "\n")
    static let openParenthesis = UInt8(ascii: "(")
    static let closeParenthesis = UInt8(ascii: ")")
    static let comma = UInt8(ascii: ",")
    static let semicolon = UInt8(ascii: ";")
    static let period = UInt8(ascii: ".")
    static let equals = UInt8(ascii: "=")
    static let at = UInt8(ascii: "@")
    static let zero = UInt8(ascii: "0")

    @inline(__always) static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always) static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    @inline(__always) static func isLetter(_ byte: UInt8) -> Bool {
        (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A
    }

    // The bytes of a name without quotes. A name can have letters outside ASCII.
    @inline(__always) static func isName(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == 0x5F || byte == 0x24 || byte >= 0x80
    }
}
