import Foundation
import NexusCore
import NexusRuntime
import NexusSQL
import NexusSupervisor

// A foreign key between a table that moves in a swap and a table that stays, or a key of the file that names
// the database, such as REFERENCES `shop`.`customers`. RENAME TABLE takes the key along, so the key then
// points to a helper database, and the server refuses each new row. So Nexus makes it again. The key is in
// the note on the disk, because both servers refuse to drop and add a key with the same name in one ALTER
// TABLE.
struct MySQLMovedKey: Codable, Sendable, Equatable {
    // The database of the table with the key. It can be another one than the database of the import.
    let database: String
    let table: String
    let name: String
    let columns: [String]
    let parent: String
    let parentColumns: [String]
    let onUpdate: String
    let onDelete: String
    // The table comes from the file.
    let arrives: Bool
    // The table that the key points to comes from the file.
    let parentArrives: Bool

    // Without a rule, MySQL gives a key NO ACTION and MariaDB gives it RESTRICT. An ALTER TABLE of MariaDB
    // changes a RESTRICT in the statement into NO ACTION. So a key with the standard rule names none.
    func definition(parentDatabase: String, on kind: DatabaseKind) -> String {
        let standard = kind == .mysql ? "NO ACTION" : "RESTRICT"
        let list = { (names: [String]) in names.map(SQLName.quoted).joined(separator: ", ") }
        let rules = [("UPDATE", onUpdate), ("DELETE", onDelete)].filter { $0.1 != standard }.map { " ON \($0.0) \($0.1)" }.joined()

        return "FOREIGN KEY (\(list(columns))) REFERENCES \(SQLName.quoted(parentDatabase)).\(SQLName.quoted(parent)) (\(list(parentColumns)))\(rules)"
    }
}

extension MySQLSwap {
    private static let keyCheck = "nexus_key_check"

    // The tables of live whose place the tables of new take. The disk of a Mac does not tell Orders from
    // orders.
    func replacedTables(live: String, new: String) async throws -> [String] {
        let arriving = Set(try await tables(of: new).map { $0.lowercased() })
        return try await tables(of: live).filter { arriving.contains($0.lowercased()) }
    }

    // replaced is nil when all tables of live go away. A key of a table that stays is then a key of another
    // database, and Nexus refuses such an import before the load.
    func movedKeys(live: String, new: String, replaced: [String]?) async throws -> [MySQLMovedKey] {
        let liveTables = try await tables(of: live)
        let leaving = Set((replaced ?? liveTables).map { $0.lowercased() })
        let arriving = Set(try await tables(of: new).map { $0.lowercased() })
        let toLive = try await keys(to: live)

        let staying = replaced == nil ? [] : toLive.filter { key in
            let leaves = key.database.lowercased() == live.lowercased() && leaving.contains(key.table.lowercased())
            return !leaves && !HelperDatabase.isHelper(key.database) && leaving.contains(key.parent.lowercased())
        }
        // The file names the database in these keys. A key to a table that stays is right already.
        let byName = toLive.filter { $0.database.lowercased() == new.lowercased() && leaving.contains($0.parent.lowercased()) }
        let coming = try await keys(to: new).filter { !arriving.contains($0.parent.lowercased()) }

        func moved(_ key: KeyFacts, arrives: Bool) -> MySQLMovedKey {
            MySQLMovedKey(
                database: arrives ? live : key.database,
                table: key.table,
                name: key.name,
                columns: key.columns,
                parent: key.parent,
                parentColumns: key.parentColumns,
                onUpdate: key.onUpdate,
                onDelete: key.onDelete,
                arrives: arrives,
                parentArrives: arriving.contains(key.parent.lowercased())
            )
        }

        return staying.map { moved($0, arrives: false) } + (byName + coming).map { moved($0, arrives: true) }
    }

    // Nothing goes back after the tables moved. So the server must accept each key before that, on an empty
    // copy of its table.
    func check(_ keys: [MySQLMovedKey], live: String, new: String) async throws {
        let copy = Self.place(new, Self.keyCheck)

        for key in keys {
            let table = Self.place(key.arrives ? new : key.database, key.table)

            do {
                try await client.query("""
                    \(keySettings) \
                    DROP TABLE IF EXISTS \(copy); \
                    CREATE TABLE \(copy) LIKE \(table); \
                    ALTER TABLE \(copy) ADD \(key.definition(parentDatabase: key.parentArrives ? new : live, on: tools.kind)); \
                    DROP TABLE \(copy)
                    """)
            } catch CommandError.failed(_, _, let output) {
                throw RuntimeError.unsupported("The table \(key.table) has a foreign key to \(key.parent), and the server does not accept that key after this import. \(ErrorDetails.summary(of: output))")
            }
        }
    }

    // The statements for the keys that do not point to live. They can run again after a stop, also after
    // one between the DROP and the ADD.
    func keyScript(_ note: Note) async throws -> String {
        guard let keys = note.movedKeys, !keys.isEmpty else {
            return ""
        }

        let places = try await keyPlaces(names: Set(keys.map(\.name)))

        return keyScript(keys.compactMap { key in
            let place = places.first { $0.isPlace(of: key) }
            return place?.parentDatabase.lowercased() == note.live.lowercased() ? nil : (key, place != nil)
        }, live: note.live)
    }

    private var keySettings: String {
        (["SET SESSION foreign_key_checks = 0"] + MySQLLoad.foreignKeySQL(for: tools)).map { "\($0);" }.joined(separator: " ")
    }

    func keyScript(_ keys: [(key: MySQLMovedKey, exists: Bool)], live: String) -> String {
        guard !keys.isEmpty else {
            return ""
        }

        return "\(keySettings)\n" + keys.map { key, exists in
            let table = Self.place(key.database, key.table)
            let drop = exists ? "ALTER TABLE \(table) DROP FOREIGN KEY \(SQLName.quoted(key.name));\n" : ""
            return drop + "ALTER TABLE \(table) ADD CONSTRAINT \(SQLName.quoted(key.name)) \(key.definition(parentDatabase: live, on: tools.kind));\n"
        }.joined()
    }

    private struct KeyPlace {
        let database: String
        let table: String
        let name: String
        let parentDatabase: String

        func isPlace(of key: MySQLMovedKey) -> Bool {
            database.lowercased() == key.database.lowercased() && table.lowercased() == key.table.lowercased() && name.lowercased() == key.name.lowercased()
        }
    }

    private func keyPlaces(names: Set<String>) async throws -> [KeyPlace] {
        let list = names.sorted().map(SQLName.string).joined(separator: ", ")
        let rows = try await client.rows("SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, REFERENCED_TABLE_SCHEMA FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_NAME IS NOT NULL AND CONSTRAINT_NAME IN (\(list))")

        return rows.filter { $0.count == 4 }.map { $0.map(MySQLPoint.unescaped) }.map { row in
            KeyPlace(database: row[0], table: row[1], name: row[2], parentDatabase: row[3])
        }
    }

    private struct KeyFacts {
        let database: String
        let table: String
        let name: String
        let columns: [String]
        let parent: String
        let parentColumns: [String]
        let onUpdate: String
        let onDelete: String
    }

    private func keys(to database: String) async throws -> [KeyFacts] {
        let rows = try await client.rows("""
            SELECT k.TABLE_SCHEMA, k.TABLE_NAME, k.CONSTRAINT_NAME, k.COLUMN_NAME, k.REFERENCED_TABLE_NAME, k.REFERENCED_COLUMN_NAME, r.UPDATE_RULE, r.DELETE_RULE \
            FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r \
            ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME AND r.TABLE_NAME = k.TABLE_NAME \
            WHERE k.REFERENCED_TABLE_SCHEMA = \(SQLName.string(database)) \
            ORDER BY k.TABLE_SCHEMA, k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """).filter { $0.count == 8 }.map { $0.map(MySQLPoint.unescaped) }

        return Dictionary(grouping: rows) { $0[..<3].joined(separator: "\n") }.sorted { $0.key < $1.key }.compactMap { _, columns in
            columns.first.map { first in
                KeyFacts(
                    database: first[0],
                    table: first[1],
                    name: first[2],
                    columns: columns.map { $0[3] },
                    parent: first[4],
                    parentColumns: columns.map { $0[5] },
                    onUpdate: first[6],
                    onDelete: first[7]
                )
            }
        }
    }
}
