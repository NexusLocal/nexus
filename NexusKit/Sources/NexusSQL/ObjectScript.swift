import Foundation

// The views, triggers, routines and events of a dump, as statements for a database that has its tables
// already. Each statement keeps the settings of the dump around it, because the server stores the
// sql_mode and the character set with a trigger, a routine and an event.
public struct ObjectScript: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public let object: SQLObject
        // The settings since the item before it.
        public let settings: [SQLObject]
    }

    private let items: [Item]
    private let lastSettings: [SQLObject]

    public init(_ objects: [SQLObject]) {
        var items: [Item] = []
        var settings: [SQLObject] = []

        for object in objects {
            if object.kind == .setting || object.kind == .databaseSetting {
                settings.append(object)
            } else {
                items.append(Item(object: object, settings: settings))
                settings = []
            }
        }

        self.items = items
        lastSettings = settings
    }

    public var isEmpty: Bool { items.isEmpty }

    public func names(of kind: SQLObject.Kind) -> [String] {
        var names: [String] = []

        for item in items where item.object.kind == kind && !item.object.drops && !names.contains(item.object.name) {
            names.append(item.object.name)
        }

        return names
    }

    // The text of a routine without the settings, to find a routine that did not change.
    public func statement(_ kind: SQLObject.Kind, _ name: String) -> Data? {
        items.last { $0.object.kind == kind && $0.object.name == name && !$0.object.drops }?.object.sql
    }

    // These run while the tables have a lock, so they leave out each change of the database.
    public func triggers() -> Data {
        script(settings: [.setting]) { _, object in object.kind == .trigger && !object.drops ? object : nil }
    }

    // The views, routines and events. unchanged holds the routines that the database has already, with
    // the same text. A view that exists gets its new text in one step, so a site that reads it at that
    // moment sees no error. mysqldump first makes each view as a row of numbers, because a view can
    // read a later view. Only a view that does not exist yet needs that.
    public func others(existingViews: Set<String>, unchanged: Set<String>) -> Data {
        var seenViews: Set<String> = []
        let lastOfView = Dictionary(items.indices.filter { items[$0].object.kind == .view && !items[$0].object.drops }.map { (items[$0].object.name, $0) }) { _, last in last }

        return script(settings: [.setting, .databaseSetting]) { index, object in
            switch object.kind {
            case .setting, .databaseSetting, .trigger:
                return nil
            case .view:
                guard !object.drops else {
                    return nil
                }

                let isFirst = seenViews.insert(object.name).inserted

                guard lastOfView[object.name] == index || isFirst && !existingViews.contains(object.name) else {
                    return nil
                }

                return Self.replacing(object)
            case .procedure, .function, .event, .package:
                return unchanged.contains(Self.key(object.kind, object.name)) ? nil : object
            }
        }
    }

    public static func key(_ kind: SQLObject.Kind, _ name: String) -> String {
        "\(kind.rawValue) \(name)"
    }

    private func script(settings kinds: Set<SQLObject.Kind>, _ change: (Int, SQLObject) -> SQLObject?) -> Data {
        var result = Data()

        for (index, item) in items.enumerated() {
            for setting in item.settings where kinds.contains(setting.kind) {
                result += setting.script
            }

            if let object = change(index, item.object) {
                result += object.script
            }
        }

        for setting in lastSettings where kinds.contains(setting.kind) {
            result += setting.script
        }

        return result
    }

    // CREATE becomes CREATE OR REPLACE.
    private static func replacing(_ object: SQLObject) -> SQLObject {
        let statement = SQLStatement(Array(object.sql))

        guard let create = statement.tokens.first, statement.word(0) == "CREATE", statement.word(1) != "OR" else {
            return object
        }

        var changed = object
        changed.sql = Data(statement.bytes[..<create.range.upperBound]) + Data(" OR REPLACE".utf8) + Data(statement.bytes[create.range.upperBound...])
        return changed
    }
}
