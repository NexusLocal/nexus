import Foundation

// Changes a dump of MySQL or MariaDB so that it loads on another server. A view, a trigger, a routine
// and an event name the user that made them (DEFINER), and a server without that user refuses them.
// MariaDB also writes the name of the database into DEFAULT nextval(`shop`.`invoice_seq`). The
// filter reads each statement as the client does. So a row, a text and the body of a routine stay
// as they are.
public final class ExportFilter {
    private var buffer: [UInt8] = []
    private var position = 0
    private var delimiter: [UInt8] = [Byte.semicolon]
    private var readsBackslashAsText = false
    private var savedModes: [String: Bool] = [:]
    private var isAtStart = true
    private var nextSearch = 0
    public private(set) var changedStatements = 0

    public init() {}

    public func feed(_ bytes: UnsafeRawBufferPointer, write: ([UInt8]) throws -> Void) throws {
        if position > 0 {
            buffer.removeFirst(position)
            position = 0
        }

        buffer.append(contentsOf: bytes)

        // A large value comes in many parts. A search from its start after each part would take longer
        // and longer.
        guard buffer.count >= nextSearch else {
            return
        }

        if isAtStart {
            isAtStart = false
            removeSandboxLine()
        }

        try run(isWholeRest: false, write: write)
        nextSearch = (buffer.count - position) * 2
    }

    // The first line of a new mariadb-dump. A client that does not know it stops there.
    private func removeSandboxLine() {
        guard buffer.starts(with: Array("/*M!999999\\-".utf8)) || buffer.starts(with: Array("/*!999999\\-".utf8)), let line = buffer.firstIndex(of: Byte.newline) else {
            return
        }

        buffer.removeFirst(line + 1)
    }

    public func finish(write: ([UInt8]) throws -> Void) throws {
        try run(isWholeRest: true, write: write)

        if position < buffer.count {
            try write(Array(buffer[position...]))
            position = buffer.count
        }
    }

    // The rows are most of a dump. So a part that needs no change goes out in one piece.
    private func run(isWholeRest: Bool, write: ([UInt8]) throws -> Void) throws {
        let start = position
        var unwritten = start

        while let end = nextEnd(isWholeRest: isWholeRest) {
            if let changed = changed(position..<end) {
                if unwritten < position {
                    try write(Array(buffer[unwritten..<position]))
                }

                try write(changed)
                unwritten = end
            }

            position = end
        }

        if unwritten < position {
            try write(Array(buffer[unwritten..<position]))
        }
    }

    // The end of the next piece: spaces and comments, a line with DELIMITER, or a statement.
    private func nextEnd(isWholeRest: Bool) -> Int? {
        guard position < buffer.count else {
            return nil
        }

        return buffer.withUnsafeBufferPointer { whole in
            let bytes = UnsafeBufferPointer(rebasing: whole[position...])
            let scanner = SQLScanner(bytes: bytes, delimiter: delimiter, readsBackslashAsText: readsBackslashAsText, isWholeRest: isWholeRest)

            guard let start = scanner.endOfBlank(from: 0) else {
                return nil
            }

            guard start == 0 else {
                return position + start
            }

            if Self.starts(bytes, with: "DELIMITER") {
                guard let line = bytes.firstIndex(of: Byte.newline) else {
                    return isWholeRest ? whole.count : nil
                }

                return position + line + 1
            }

            return scanner.endOfStatement(from: 0).map { position + $0 + delimiter.count }
        }
    }

    private static func starts(_ bytes: some Collection<UInt8>, with word: String) -> Bool {
        String(decoding: bytes.prefix(word.utf8.count), as: UTF8.self).uppercased() == word
    }

    // The new bytes of this piece, or nil when it stays as it is.
    private func changed(_ range: Range<Int>) -> [UInt8]? {
        let piece = buffer[range]

        guard !Self.starts(piece, with: "INSERT"), !Self.starts(piece, with: "--"), let first = piece.first, !Byte.isSpace(first) else {
            return nil
        }

        if Self.starts(piece, with: "DELIMITER") {
            let words = String(decoding: piece, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            delimiter = words.count > 1 ? Array(words[1].utf8) : delimiter
            return nil
        }

        let bytes = Array(piece)
        let statement = SQLStatement(bytes, readsBackslashAsText: readsBackslashAsText)

        switch statement.word(0) {
        case "SET":
            noteMode(statement)
            return nil
        case "CREATE":
            guard let removed = statement.word(1) == "TABLE" ? sequenceDatabases(statement) : definer(statement) else {
                return nil
            }

            changedStatements += 1
            return removed
        default:
            return nil
        }
    }

    // SET @saved_sql_mode = @@sql_mode, then SET sql_mode = '...', and SET sql_mode = @saved_sql_mode.
    private func noteMode(_ statement: SQLStatement) {
        for index in statement.tokens.indices where statement.word(index) == "SQL_MODE" {
            let isRead = statement.isSymbol(index - 1, Byte.at)

            if isRead, let name = savedName(statement, before: index) {
                savedModes[name] = readsBackslashAsText
            }

            guard !isRead, statement.isSymbol(index + 1, Byte.equals) else {
                continue
            }

            if statement.isSymbol(index + 2, Byte.at) {
                readsBackslashAsText = statement.word(index + 3).flatMap { savedModes[$0] } ?? false
            } else if statement.tokens.indices.contains(index + 2) {
                readsBackslashAsText = String(decoding: statement.bytes[statement.tokens[index + 2].range], as: UTF8.self).uppercased().contains("NO_BACKSLASH_ESCAPES")
            }
        }
    }

    // The name in front of = @@sql_mode or := @@session.sql_mode.
    private func savedName(_ statement: SQLStatement, before index: Int) -> String? {
        var place = index - 1

        while place > 0, statement.isSymbol(place, Byte.at) || statement.isSymbol(place, Byte.period) || statement.word(place) == "SESSION" {
            place -= 1
        }

        guard statement.isSymbol(place, Byte.equals) else {
            return nil
        }

        place -= statement.isSymbol(place - 1, UInt8(ascii: ":")) ? 2 : 1
        return statement.word(place)
    }

    private static let wordsBeforeDefiner: Set<String> = ["OR", "REPLACE", "ALGORITHM", "UNDEFINED", "MERGE", "TEMPTABLE", "AGGREGATE"]

    // Only the head of the statement can have the DEFINER. The body of a routine can hold the same
    // words as a text.
    private func definer(_ statement: SQLStatement) -> [UInt8]? {
        var index = 1

        while let word = statement.word(index), word != "DEFINER" {
            guard Self.wordsBeforeDefiner.contains(word) else {
                return nil
            }

            index += statement.isSymbol(index + 1, Byte.equals) ? 2 : 1
        }

        guard statement.word(index) == "DEFINER", statement.isSymbol(index + 1, Byte.equals), statement.tokens.indices.contains(index + 2) else {
            return nil
        }

        let last = statement.isSymbol(index + 3, Byte.at) ? index + 4 : index + 2

        guard statement.tokens.indices.contains(last) else {
            return nil
        }

        return Self.removing(statement.tokens[index].range.lowerBound..<statement.tokens[last].range.upperBound, from: statement.bytes)
    }

    // /*!50017 DEFINER=`root`@`localhost`*/ goes with its marks, because an empty mark is an error for
    // some servers.
    private static func removing(_ range: Range<Int>, from bytes: [UInt8]) -> [UInt8] {
        var start = range.lowerBound
        var end = range.upperBound

        let markStart = bytes.withUnsafeBufferPointer { buffer in
            (max(0, start - 14)..<start).last { index in
                SQLScanner(bytes: buffer).versionMark(at: index).map { mark in
                    mark <= start && buffer[mark..<start].allSatisfy(Byte.isSpace)
                } ?? false
            }
        }
        let afterSpace = bytes[end...].firstIndex { !Byte.isSpace($0) } ?? bytes.count

        if let markStart, afterSpace + 1 < bytes.count, bytes[afterSpace] == Byte.star, bytes[afterSpace + 1] == Byte.slash {
            start = markStart
            end = afterSpace + 2
        }

        while end < bytes.count, bytes[end] == 0x20 {
            end += 1
        }

        return Array(bytes[..<start]) + Array(bytes[end...])
    }

    private func sequenceDatabases(_ statement: SQLStatement) -> [UInt8]? {
        var bytes = statement.bytes
        var hasChanged = false

        for index in statement.tokens.indices.reversed() where ["NEXTVAL", "LASTVAL"].contains(statement.word(index) ?? "") {
            guard statement.isSymbol(index + 1, Byte.openParenthesis), statement.isSymbol(index + 3, Byte.period), statement.tokens.indices.contains(index + 4) else {
                continue
            }

            bytes.removeSubrange(statement.tokens[index + 2].range.lowerBound..<statement.tokens[index + 4].range.lowerBound)
            hasChanged = true
        }

        return hasChanged ? bytes : nil
    }
}
