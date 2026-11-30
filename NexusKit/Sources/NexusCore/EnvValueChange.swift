import Foundation

// One key of a .env that Nexus changes, for a sheet that shows the old and the new value.
// oldValue is nil when the .env has no line for the key. newValue nil removes the line, and the
// old line stays only as a comment line.
public struct EnvValueChange: Codable, Sendable, Hashable {
    public let key: String
    public let oldValue: String?
    public let newValue: String?

    public init(key: String, oldValue: String?, newValue: String?) {
        self.key = key
        self.oldValue = oldValue
        self.newValue = newValue
    }

    // Two database connections can read the same key. A key changes one time, with the change of
    // the first list that has it. So each list keeps only the keys that no list before it has.
    public static func withoutRepeatedKeys(_ lists: [[EnvValueChange]]) -> [[EnvValueChange]] {
        var keys: Set<String> = []

        return lists.map { list in
            list.filter { keys.insert($0.key).inserted }
        }
    }
}
