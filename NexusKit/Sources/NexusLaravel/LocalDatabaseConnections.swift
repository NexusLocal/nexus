import Foundation
import NexusCore

// A database connection of a Laravel application that reaches a server on this Mac. The move from
// Herd copies the database of each one, and not only the database of DB_DATABASE (decision 3 of
// group 12). port is nil when the configuration names no port. socket is set for a socket file.
public struct LocalDatabaseConnection: Sendable, Equatable {
    public let name: String
    public let driver: String
    public let port: Int?
    public let socket: String?
    public let database: String
    public let account: DatabaseAccount
    public let isDefault: Bool

    public init(name: String, driver: String, port: Int?, socket: String?, database: String, account: DatabaseAccount, isDefault: Bool = false) {
        self.name = name
        self.driver = driver
        self.port = port
        self.socket = socket
        self.database = database
        self.account = account
        self.isDefault = isDefault
    }
}

public enum LocalDatabaseConnections {
    static let drivers: Set<String> = ["mysql", "mariadb", "pgsql", "mongodb"]

    // A connection with a URL or a MongoDB DSN, on another computer or without a database name is
    // not part of a move. The default connection comes first. config/database.php of a new Laravel
    // application has a connection for each driver, and these connections read the keys of the
    // default connection. So the caller checks each other connection against its server.
    public static func of(_ configuration: LaravelConfiguration) -> [LocalDatabaseConnection] {
        let settings = configuration.settings
        let defaultName = settings["database.default"]?.value.description ?? ""
        let names = configuration.databaseConnections.filter { $0 == defaultName } + configuration.databaseConnections.filter { $0 != defaultName }

        return names.compactMap { name in
            let path = "database.connections.\(name)"
            let text = { (key: String) in WorkspaceEnvPlan.value(key, at: path, settings: settings).map(\.description).flatMap { $0 == "null" ? nil : $0 } ?? "" }
            let driver = text("driver")
            let database = text("database")

            guard drivers.contains(driver), !database.isEmpty, text("url").isEmpty, text("dsn").isEmpty, WorkspaceEnvPlan.isLocal(path, settings: settings) else {
                return nil
            }

            let socket = text("unix_socket")

            return LocalDatabaseConnection(
                name: name,
                driver: driver,
                port: WorkspaceEnvPlan.port(path, settings: settings),
                socket: socket.isEmpty ? nil : socket,
                database: database,
                account: DatabaseAccount(user: text("username"), password: text("password")),
                isDefault: name == defaultName
            )
        }
    }
}
