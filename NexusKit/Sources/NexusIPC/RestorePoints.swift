import Foundation
import NexusCore

// The database that a restore point belongs to: one on a server of Nexus, or the file of SQLite.
public enum RestorePointTarget: Codable, Sendable, Equatable {
    case server(DatabaseTarget, database: String)
    // The real path of the file.
    case file(path: String)

    // The name of the database in a text.
    public var displayName: String {
        switch self {
        case .server(_, let database): database
        case .file(let path): (path as NSString).lastPathComponent
        }
    }

    // nil for a file of SQLite.
    public var server: DatabaseTarget? {
        if case .server(let server, _) = self {
            return server
        }

        return nil
    }

    public var isInWorkspace: Bool {
        if case .server(.workspace, _) = self {
            return true
        }

        return false
    }
}

// Why Nexus saved a restore point. It also gives the name of a point that the user gave no name.
public enum RestorePointReason: Codable, Sendable, Equatable {
    case user
    case agent(name: String)
    // A command that empties the database or changes its tables, for example php artisan migrate:fresh.
    case command(String)
    case goingBack
    case dumpImport(file: String)
    case daily

    public var standardName: String {
        switch self {
        case .user, .agent: "Restore point"
        case .command(let command): "Before \(command)"
        case .goingBack: "Before going back"
        case .dumpImport(let file): "Before the import of \(file)"
        case .daily: "Every day"
        }
    }
}

public enum RestorePointState: Codable, Sendable, Equatable {
    case ready
    // Nexus still makes the file, from a clone of the data. The database does not wait for it.
    case writing
    case failed(message: String)
}

// A saved state of one database.
public struct RestorePoint: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    // Counts up for each database. The nexus command uses it.
    public let number: Int
    public let name: String
    public let target: RestorePointTarget
    public let reason: RestorePointReason
    public let site: String?
    public let workspace: String?
    public let saved: Date
    // nil when it stays until the user removes it.
    public let keptUntil: Date?
    // nil when the point shares its data with the database, so its own size is not known.
    public let bytes: Int64?
    public let state: RestorePointState
    // What the point does not have, for example a view that does not work.
    public let notice: String?

    public init(id: String, number: Int, name: String, target: RestorePointTarget, reason: RestorePointReason, site: String? = nil, workspace: String? = nil, saved: Date, keptUntil: Date? = nil, bytes: Int64? = nil, state: RestorePointState = .ready, notice: String? = nil) {
        self.id = id
        self.number = number
        self.name = name
        self.target = target
        self.reason = reason
        self.site = site
        self.workspace = workspace
        self.saved = saved
        self.keptUntil = keptUntil
        self.bytes = bytes
        self.state = state
        self.notice = notice
    }
}

public struct RestorePointList: Codable, Sendable, Equatable {
    // The newest first.
    public let points: [RestorePoint]

    public init(points: [RestorePoint]) {
        self.points = points
    }

    public var bytes: Int64 {
        points.reduce(0) { $0 + ($1.bytes ?? 0) }
    }
}

// Settings > Databases.
public struct RestorePointSettings: Codable, Sendable, Equatable {
    public static let standardDays = 7
    // Before a command, for each database.
    public static let mostBeforeCommands = 10

    // Before a command that empties the database.
    public var beforeEmptying: Bool
    // Before each php artisan migrate.
    public var beforeMigrating: Bool
    public var everyDay: Bool
    // How long a point stays that Nexus or an agent made.
    public var days: Int

    public init(beforeEmptying: Bool = true, beforeMigrating: Bool = false, everyDay: Bool = false, days: Int = RestorePointSettings.standardDays) {
        self.beforeEmptying = beforeEmptying
        self.beforeMigrating = beforeMigrating
        self.everyDay = everyDay
        self.days = days
    }
}

// The answer to a save.
public struct SavedRestorePoint: Codable, Sendable, Equatable {
    public let point: RestorePoint
    // The size of the data in the database.
    public let databaseBytes: Int64?
    public let seconds: Double

    public init(point: RestorePoint, databaseBytes: Int64? = nil, seconds: Double) {
        self.point = point
        self.databaseBytes = databaseBytes
        self.seconds = seconds
    }
}

// The answer to going back. undo is the restore point of the state before it. It is nil when the
// database was gone.
public struct RestoredDatabase: Codable, Sendable, Equatable {
    public let point: RestorePoint
    public let undo: RestorePoint?
    public let savingSeconds: Double
    public let seconds: Double

    public init(point: RestorePoint, undo: RestorePoint?, savingSeconds: Double, seconds: Double) {
        self.point = point
        self.undo = undo
        self.savingSeconds = savingSeconds
        self.seconds = seconds
    }
}

// A database of a site for the lists of the app and the nexus command. connection is the name in the
// configuration of the application.
public struct RestorePointPlace: Codable, Sendable, Equatable {
    public let target: RestorePointTarget
    public let kind: DatabaseKind?
    public let connection: String?

    public init(target: RestorePointTarget, kind: DatabaseKind?, connection: String? = nil) {
        self.target = target
        self.kind = kind
        self.connection = connection
    }
}

// A command that the php or the wp link is about to run, and the database that the application gives it
// with the same options and the same environment. A Laravel application gives a configuration with only
// the connection of the command. WordPress gives DB_NAME and DB_HOST.
public struct CommandCheck: Codable, Sendable, Equatable {
    public struct WordPress: Codable, Sendable, Equatable {
        public let database: String
        public let host: String

        public init(database: String, host: String) {
            self.database = database
            self.host = host
        }
    }

    public let command: DatabaseCommand
    public let folder: String
    public let laravel: LaravelConfiguration?
    public let wordPress: WordPress?

    public init(command: DatabaseCommand, folder: String, laravel: LaravelConfiguration? = nil, wordPress: WordPress? = nil) {
        self.command = command
        self.folder = folder
        self.laravel = laravel
        self.wordPress = wordPress
    }
}

// The development database that a command is about to empty or change.
public struct CommandDatabase: Codable, Sendable, Equatable {
    public let target: RestorePointTarget
    public let bytes: Int64
    public let site: String?

    public init(target: RestorePointTarget, bytes: Int64, site: String?) {
        self.target = target
        self.bytes = bytes
        self.site = site
    }
}

public enum ExportFormat: String, Codable, Sendable, CaseIterable {
    case sqlGzip = "sql_gzip"
    case sql
    case postgresqlArchive = "postgresql_archive"
    case mongodbArchive = "mongodb_archive"
    case sqlite

    public static func formats(of kind: DatabaseKind?) -> [ExportFormat] {
        switch kind {
        case .mysql, .mariadb: [.sqlGzip, .sql]
        case .postgresql: [.sqlGzip, .sql, .postgresqlArchive]
        case .mongodb: [.mongodbArchive]
        case nil: [.sqlite]
        }
    }

    public var fileExtension: String {
        switch self {
        case .sqlGzip: "sql.gz"
        case .sql: "sql"
        case .postgresqlArchive: "dump"
        case .mongodbArchive: "archive.gz"
        case .sqlite: "sqlite"
        }
    }

    public var displayName: String {
        switch self {
        case .sqlGzip: "SQL, compressed (.sql.gz)"
        case .sql: "SQL (.sql)"
        case .postgresqlArchive: "pg_dump archive (.dump)"
        case .mongodbArchive: "mongodump archive (.archive.gz)"
        case .sqlite: "Copy of the file (.sqlite)"
        }
    }
}

public struct DatabaseExport: Codable, Sendable, Equatable {
    public enum Source: Codable, Sendable, Equatable {
        case database(RestorePointTarget)
        case restorePoint(id: String)

        public var target: RestorePointTarget? {
            if case .database(let target) = self {
                return target
            }

            return nil
        }
    }

    public let source: Source
    public let file: String
    public let format: ExportFormat

    public init(source: Source, file: String, format: ExportFormat) {
        self.source = source
        self.file = file
        self.format = format
    }
}

// loadCommand is the command that loads the file on another server, for a file that needs more than
// its name.
public struct ExportedDatabase: Codable, Sendable, Equatable {
    public let file: String
    public let bytes: Int64
    public let notice: String?
    public let loadCommand: String?

    public init(file: String, bytes: Int64, notice: String? = nil, loadCommand: String? = nil) {
        self.file = file
        self.bytes = bytes
        self.notice = notice
        self.loadCommand = loadCommand
    }
}
