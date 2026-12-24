import Foundation

// What nexus load-dump loads and how. nexusd gives it as JSON.
public struct SQLLoadPlan: Codable, Sendable, Equatable {
    public var client: String
    // The option file of the client. It holds the address and the password.
    public var optionsFile: String
    public var database: String
    public var connections = 8
    // The indexes of a table with more rows than this many bytes come after its rows.
    public var largeTable = 4_000_000
    // Each connection runs these statements before the first statement of the file.
    public var sessionSQL: [String] = []
    // Only the connections for the rows and the indexes run these.
    public var rowSessionSQL: [String] = []
    // A file from a MariaDB goes into a MySQL.
    public var convertsFromMariaDB = false
    // The views, triggers, routines and events go into the report and not into the database. They
    // need the final name of the database, so nexusd makes them after the swap of the tables.
    public var keepsObjectsForLater = false
    // Reads the file only for these objects.
    public var readsOnlyObjects = false
    public var report: String?

    public init(client: String, optionsFile: String, database: String) {
        self.client = client
        self.optionsFile = optionsFile
        self.database = database
    }
}

public struct SQLLoadReport: Codable, Sendable, Equatable {
    // The server changed a value, for example because it was too long for its column.
    public struct ChangedRows: Codable, Sendable, Equatable {
        public var table: String
        public var message: String
        public var count: Int
    }

    private static let shownChanges = 5

    // What the user must know after a load, or nil when each value stayed the same. The server gives
    // the number of a row in its INSERT and not in its table, so the text leaves it out.
    public static func notice(of changes: [ChangedRows], server: String) -> String? {
        guard !changes.isEmpty else {
            return nil
        }

        let texts = changes.map { change in
            let message = LoadWarning.group(change.message).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return change.table.isEmpty ? "\(message)." : "\(change.table): \(message)."
        }
        let shown = texts.prefix(shownChanges).joined(separator: " ")
        let rest = texts.count - shownChanges
        let more = rest > 0 ? " \(server) gave \(rest) more of these messages." : ""

        return "\(server) could not keep each value as it is. \(shown)\(more)"
    }

    public var tables: [String] = []
    public var changedRows: [ChangedRows] = []
    public var objects: [SQLObject] = []
    public var inserts = 0
    public var insertsInOrder = 0
    public var waits = 0
    // The table and the error of each statement that ran again, for example after a deadlock.
    public var retries: [String] = []
    public var tablesWithLateIndexes = 0

    public init() {}
}

// A statement for a view, a trigger, a routine or an event, or a setting that such a statement needs.
public struct SQLObject: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case setting
        // ALTER DATABASE. The server refuses it while a client holds locks.
        case databaseSetting = "database_setting"
        case view
        case trigger
        case procedure
        case function
        case event
        case package
    }

    public var kind: Kind
    public var name: String
    public var drops: Bool
    public var sql: Data
    public var delimiter: String
    // The table of a trigger.
    public var table: String?

    public init(kind: Kind, name: String = "", drops: Bool = false, sql: Data, delimiter: String = ";", table: String? = nil) {
        self.kind = kind
        self.name = name
        self.drops = drops
        self.sql = sql
        self.delimiter = delimiter
        self.table = table
    }

    // The statement for the client of the server.
    public var script: Data {
        guard delimiter != ";" else {
            return sql + Data("\n;\n".utf8)
        }

        return Data("DELIMITER \(delimiter)\n".utf8) + sql + Data("\n\(delimiter)\nDELIMITER ;\n".utf8)
    }
}
