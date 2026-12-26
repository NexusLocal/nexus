import Foundation

// An INSERT with plain values only: texts, numbers, hexadecimal values and NULL. The order of such
// statements does not matter for a table with a primary key. So they can go over more connections.
struct PlainInsert: Equatable {
    let table: String
    // The index after the semicolon.
    let end: Int
    // The server gives a number to at least one row, because the row has no AUTO_INCREMENT number of
    // its own. The order of the rows then counts.
    let letsServerNumber: Bool
    // INSERT IGNORE keeps the first of two rows with the same key. So the order counts too.
    let keepsFirstRow: Bool

    enum Scan: Equatable {
        case plain(PlainInsert)
        case other
        case needsMore
    }

    // The place of the AUTO_INCREMENT column in the rows of an INSERT.
    enum Counter {
        case none
        case missing
        case column(Int)
    }

    static func scan(_ scanner: SQLScanner, from start: Int, zeroGivesNumber: Bool, readsDoubleQuotesAsName: Bool, counter: (_ table: String, _ columns: [String]?) -> Counter) -> Scan {
        var reader = Reader(scanner: scanner, index: start, zeroGivesNumber: zeroGivesNumber, readsDoubleQuotesAsName: readsDoubleQuotesAsName)

        do {
            return .plain(try reader.read(counter: counter))
        } catch Reader.Stop.needsMore {
            return .needsMore
        } catch {
            return .other
        }
    }

    private struct Reader {
        enum Stop: Error {
            case other
            case needsMore
        }

        let scanner: SQLScanner
        var index: Int
        let zeroGivesNumber: Bool
        let readsDoubleQuotesAsName: Bool

        private var bytes: UnsafeBufferPointer<UInt8> { scanner.bytes }

        mutating func read(counter: (String, [String]?) -> Counter) throws(Stop) -> PlainInsert {
            try expect("INSERT")
            try skipSpace()

            // INTO or IGNORE INTO.
            let keepsFirstRow = try next() & 0xDF == UInt8(ascii: "G")

            if keepsFirstRow {
                try expect("IGNORE")
                try skipSpace()
            }

            try expect("INTO")
            try skipSpace()

            let table = try name()
            var columns: [String]?

            try skipSpace()

            if try current() == Byte.openParenthesis {
                columns = try columnList()
                try skipSpace()
            }

            try expect("VALUE")

            if try current() | 0x20 == UInt8(ascii: "s") {
                index += 1
            }

            let place = counter(table, columns)
            var letsServerNumber = false
            var counterColumn = -1

            switch place {
            case .none: break
            case .missing: letsServerNumber = true
            case .column(let column): counterColumn = column
            }

            while true {
                try skipSpace()

                guard try current() == Byte.openParenthesis else {
                    throw .other
                }

                index += 1

                if try row(counterColumn: counterColumn) {
                    letsServerNumber = true
                }

                try skipSpace()

                switch try current() {
                case Byte.comma: index += 1
                case Byte.semicolon: return PlainInsert(table: table, end: index + 1, letsServerNumber: letsServerNumber, keepsFirstRow: keepsFirstRow)
                default: throw .other
                }
            }
        }

        // True when the row gives no number for its AUTO_INCREMENT column.
        private mutating func row(counterColumn: Int) throws(Stop) -> Bool {
            var column = 0
            var letsServerNumber = false

            try skipSpace()

            // A row without values, for a table whose columns all have a default.
            if try current() == Byte.closeParenthesis {
                throw .other
            }

            while true {
                try skipSpace()

                let start = index
                try value()

                if column == counterColumn, givesNoNumber(start..<index) {
                    letsServerNumber = true
                }

                try skipSpace()

                switch try current() {
                case Byte.comma:
                    index += 1
                    column += 1
                case Byte.closeParenthesis:
                    index += 1
                    return letsServerNumber
                default:
                    throw .other
                }
            }
        }

        private func givesNoNumber(_ range: Range<Int>) -> Bool {
            let first = bytes[range.lowerBound]

            if first | 0x20 == UInt8(ascii: "n") {
                return true
            }

            let digits = bytes[range].drop { $0 == Byte.quote || $0 == Byte.doubleQuote }.prefix { $0 != Byte.quote && $0 != Byte.doubleQuote }

            guard !digits.isEmpty else {
                return true
            }

            return zeroGivesNumber && digits.allSatisfy { $0 == Byte.zero || $0 == Byte.period || $0 == Byte.minus || $0 == Byte.plus }
        }

        private mutating func value() throws(Stop) {
            let byte = try current()

            switch byte {
            case Byte.quote:
                try text()
            case Byte.doubleQuote where !readsDoubleQuotesAsName:
                try text()
            case Byte.plus, Byte.minus, Byte.period, UInt8(ascii: "0")...UInt8(ascii: "9"):
                try number()
            case UInt8(ascii: "_"):
                try introducer()
            default:
                guard Byte.isLetter(byte) else {
                    throw .other
                }

                try word()
            }
        }

        private mutating func text() throws(Stop) {
            guard let end = scanner.endOfQuoted(at: index) else {
                throw .needsMore
            }

            index = end
        }

        private mutating func number() throws(Stop) {
            if bytes[index] == Byte.plus || bytes[index] == Byte.minus {
                index += 1
            }

            let start = index

            // 0x with hexadecimal digits, or a number with a fraction and an exponent.
            while index < bytes.count {
                let byte = bytes[index]
                let isExponentSign = (byte == Byte.plus || byte == Byte.minus) && index > start && bytes[index - 1] | 0x20 == UInt8(ascii: "e") && !isHexadecimal(from: start)

                guard Byte.isDigit(byte) || byte == Byte.period || Byte.isLetter(byte) || isExponentSign else {
                    break
                }

                index += 1
            }

            guard index < bytes.count else {
                throw .needsMore
            }

            guard index > start, isNumber(start..<index) else {
                throw .other
            }
        }

        private func isHexadecimal(from start: Int) -> Bool {
            start + 1 < bytes.count && bytes[start] == Byte.zero && bytes[start + 1] | 0x20 == UInt8(ascii: "x")
        }

        private func isNumber(_ range: Range<Int>) -> Bool {
            guard !isHexadecimal(from: range.lowerBound) else {
                return range.count > 2 && bytes[(range.lowerBound + 2)..<range.upperBound].allSatisfy { Byte.isDigit($0) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x66) }
            }

            var hasDigit = false
            var hasPeriod = false
            var hasExponent = false

            for position in range {
                let byte = bytes[position]

                if Byte.isDigit(byte) {
                    hasDigit = true
                } else if byte == Byte.period, !hasPeriod, !hasExponent {
                    hasPeriod = true
                } else if byte | 0x20 == UInt8(ascii: "e"), hasDigit, !hasExponent {
                    hasExponent = true
                } else if byte != Byte.plus, byte != Byte.minus {
                    return false
                }
            }

            return hasDigit && Byte.isDigit(bytes[range.upperBound - 1]) || hasPeriod && hasDigit && !hasExponent
        }

        private static let introducers: Set<String> = ["_binary", "_utf8mb4", "_utf8mb3", "_utf8", "_latin1", "_ascii"]

        private mutating func introducer() throws(Stop) {
            guard Self.introducers.contains(try readWord().lowercased()) else {
                throw .other
            }

            try skipSpace()

            switch try current() {
            case Byte.quote: try text()
            case Byte.zero: try number()
            case UInt8(ascii: "x"), UInt8(ascii: "X"): try word()
            default: throw .other
            }
        }

        // x'4D', b'01', NULL, TRUE or FALSE.
        private mutating func word() throws(Stop) {
            let text = try readWord().lowercased()

            if try current() == Byte.quote, text == "x" || text == "b" {
                try self.text()
                return
            }

            guard ["null", "true", "false"].contains(text) else {
                throw .other
            }
        }

        private mutating func readWord() throws(Stop) -> String {
            let start = index

            while index < bytes.count, Byte.isName(bytes[index]) {
                index += 1
            }

            guard index < bytes.count else {
                throw .needsMore
            }

            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private mutating func name() throws(Stop) -> String {
            let byte = try current()

            guard byte == Byte.backtick else {
                let word = try readWord()

                guard !word.isEmpty else {
                    throw .other
                }

                return word
            }

            let start = index
            try text()

            guard let name = SQLStatement.identifier(Array(bytes[start..<index])[...], kind: .name) else {
                throw .other
            }

            return name
        }

        private mutating func columnList() throws(Stop) -> [String] {
            var columns: [String] = []
            index += 1

            while true {
                try skipSpace()
                columns.append(try name())
                try skipSpace()

                switch try current() {
                case Byte.comma:
                    index += 1
                case Byte.closeParenthesis:
                    index += 1
                    return columns
                default:
                    throw .other
                }
            }
        }

        private func current() throws(Stop) -> UInt8 {
            guard index < bytes.count else {
                throw .needsMore
            }

            return bytes[index]
        }

        private func next() throws(Stop) -> UInt8 {
            guard index + 1 < bytes.count else {
                throw .needsMore
            }

            return bytes[index + 1]
        }

        private mutating func skipSpace() throws(Stop) {
            while try Byte.isSpace(current()) {
                index += 1
            }
        }

        private mutating func expect(_ word: StaticString) throws(Stop) {
            for offset in 0..<word.utf8CodeUnitCount {
                guard try current() & 0xDF == word.utf8Start[offset] else {
                    throw .other
                }

                index += 1
            }
        }
    }
}
