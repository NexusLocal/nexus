import Foundation

// The part of a dump that is in memory now. The loader reads a file of any size through it.
final class SQLInput {
    static let step = 4 << 20

    private let descriptor: Int32
    private var storage: UnsafeMutablePointer<UInt8>
    private var capacity: Int
    private var start = 0
    private var end = 0
    private(set) var isAtEnd = false

    init(descriptor: Int32) {
        self.descriptor = descriptor
        capacity = Self.step * 2
        storage = .allocate(capacity: capacity)
    }

    deinit {
        storage.deallocate()
    }

    var count: Int { end - start }

    var bytes: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: storage + start, count: count)
    }

    func drop(_ count: Int) {
        start += count
    }

    // Reads at least this many bytes more, or up to the end of the file. Returns false when the file
    // has no more bytes.
    @discardableResult
    func readMore(_ wanted: Int = SQLInput.step) throws -> Bool {
        guard !isAtEnd else {
            return false
        }

        makeRoom(for: wanted)

        let target = end + wanted
        let before = end

        while end < target {
            let result = read(descriptor, storage + end, capacity - end)

            if result < 0, errno == EINTR {
                continue
            }

            guard result >= 0 else {
                throw SQLLoadFailure.incomplete("The file cannot be read: \(String(cString: strerror(errno))).")
            }

            guard result > 0 else {
                isAtEnd = true
                break
            }

            end += result
        }

        return end > before
    }

    private func makeRoom(for wanted: Int) {
        if start > 0, capacity - end < wanted {
            memmove(storage, storage + start, count)
            end -= start
            start = 0
        }

        guard capacity - end < wanted else {
            return
        }

        let larger = max(capacity * 2, end + wanted)
        let moved = UnsafeMutablePointer<UInt8>.allocate(capacity: larger)
        memcpy(moved, storage, end)
        storage.deallocate()
        storage = moved
        capacity = larger
    }

    // True when these bytes come after this offset in the part that is in memory.
    func contains(_ text: [UInt8], after offset: Int, before limit: Int) -> Bool {
        let last = min(limit, count)

        guard offset < last else {
            return false
        }

        return memmem(storage + start + offset, last - offset, text, text.count) != nil
    }
}

public enum SQLLoadFailure: Error, Equatable {
    // The loader does not understand the file. The client of the server must load it in one go into
    // an empty database.
    case notUnderstood(String)
    // The end of the file is not there, or the file is damaged. No client must load it.
    case incomplete(String)
    // A choice of the user, for example a file with two databases.
    case needsUser(String)
    // The server refused a statement.
    case refused(String)

    public static let statuses: [Int32: String] = [3: "not understood", 4: "not complete", 5: "needs the user"]

    public var status: Int32 {
        switch self {
        case .refused: 1
        case .notUnderstood: 3
        case .incomplete: 4
        case .needsUser: 5
        }
    }

    public var text: String {
        switch self {
        case .notUnderstood(let text), .incomplete(let text), .needsUser(let text), .refused(let text): text
        }
    }
}
