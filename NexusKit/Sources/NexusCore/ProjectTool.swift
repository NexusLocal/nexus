import Foundation

// The programs that nexus runs with the versions of the site in the current folder (D38). npx,
// yarn and pnpm use the Node of the site (decision 25 of group 12). The database clients use the
// package of the server that they reach (decision 24 of group 12).
public enum ProjectTool: String, Codable, Sendable, CaseIterable {
    case php
    case composer
    case node
    case npm
    case wp
    case npx
    case yarn
    case pnpm
    case mysql
    case mysqldump
    case mariadb
    case mariadbDump = "mariadb-dump"
    case mysqlcheck
    case mariadbCheck = "mariadb-check"
    case psql
    case pgDump = "pg_dump"
    case pgRestore = "pg_restore"
    case redisCLI = "redis-cli"

    // The tools that are also a command of nexus, for example nexus php -v. The other tools are
    // only a link in bin/. The shell check of the app looks at these tools (D39).
    public static let commands: [ProjectTool] = [.php, .composer, .node, .npm, .wp]

    // The package of Nexus that holds the tool. A database client has the packages of its servers.
    public var package: String {
        switch self {
        case .npm, .npx, .yarn, .pnpm: "node"
        case .wp: "wp-cli"
        default: rawValue
        }
    }

    public var runsPHP: Bool {
        switch self {
        case .php, .composer, .wp: true
        default: false
        }
    }

    // The packages of the servers that this client reaches, the package of its own name first.
    public var serverPackages: [String]? {
        switch self {
        case .mysql, .mysqldump, .mysqlcheck: ["mysql", "mariadb"]
        case .mariadb, .mariadbDump, .mariadbCheck: ["mariadb", "mysql"]
        case .psql, .pgDump, .pgRestore: ["postgresql"]
        case .redisCLI: ["redis"]
        default: nil
        }
    }

    // MySQL has no program with the name mariadb. MariaDB still has mysql, mysqldump and mysqlcheck, but
    // these print a warning that the name is old.
    public func program(in package: String) -> String {
        switch self {
        case .mysql, .mariadb: package == "mariadb" ? "mariadb" : "mysql"
        case .mysqldump, .mariadbDump: package == "mariadb" ? "mariadb-dump" : "mysqldump"
        case .mysqlcheck, .mariadbCheck: package == "mariadb" ? "mariadb-check" : "mysqlcheck"
        default: rawValue
        }
    }
}

// The bin folder of Nexus has a link to the nexus command for nexus itself and for each tool. A
// link that is called php runs as nexus php. The PATH setting puts this folder first on the PATH
// (D39). A link to an app that moved or went away does not count as a command. So the shell then
// uses the next php on the PATH.
public enum CommandLinks {
    public static let names = ["nexus"] + ProjectTool.allCases.map(\.rawValue)

    // macOS can run a downloaded app from a temporary copy in an AppTranslocation folder. A link to
    // that copy breaks at the next start of the app.
    public static func canPoint(to command: URL) -> Bool {
        let path = command.path(percentEncoded: false)
        return FileManager.default.isExecutableFile(atPath: path) && !AppLocation.isTranslocated(path: path)
    }

    public static func write(in folder: URL, command: URL, using fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = command.path(percentEncoded: false)

        for name in names {
            let link = folder.appending(path: name).path(percentEncoded: false)

            if (try? fileManager.destinationOfSymbolicLink(atPath: link)) == target {
                continue
            }

            if (try? fileManager.attributesOfItem(atPath: link)) != nil {
                try fileManager.removeItem(atPath: link)
            }

            try fileManager.createSymbolicLink(atPath: link, withDestinationPath: target)
        }
    }
}
