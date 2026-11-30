import Foundation

// The port or the socket file that the arguments of a database client name. The nexus command
// reads them, because nexusd does not get the arguments of a tool. So a password in the
// arguments stays in the terminal.
public struct ToolServer: Codable, Sendable, Equatable {
    public let port: Int?
    public let socket: String?

    public init(port: Int?, socket: String?) {
        self.port = port
        self.socket = socket
    }

    public var isEmpty: Bool {
        port == nil && socket == nil
    }

    func orElse(_ other: ToolServer) -> ToolServer {
        isEmpty ? other : self
    }
}

// A server of Nexus that a database client can reach: an instance, the server of a workspace or
// Redis. instance is the service of the package, also for the server of a workspace. folder is
// the folder of the package.
public struct ClientServer: Sendable, Equatable {
    public let instance: String
    public let package: String
    public let line: String
    public let folder: URL
    public let port: Int
    public let socket: String?
    public let running: Bool
    public let inWorkspace: Bool

    public init(instance: String, package: String, line: String, folder: URL, port: Int, socket: String? = nil, running: Bool, inWorkspace: Bool = false) {
        self.instance = instance
        self.package = package
        self.line = line
        self.folder = folder
        self.port = port
        self.socket = socket
        self.running = running
        self.inWorkspace = inWorkspace
    }
}

// A connection of the site of the folder.
public struct SiteServer: Sendable, Equatable {
    public let instance: String
    public let port: Int?

    public init(instance: String, port: Int?) {
        self.instance = instance
        self.port = port
    }
}

public struct ClientChoice: Sendable, Equatable {
    public let server: ClientServer
    // The arguments name a port or a socket of no server of Nexus, for example a server of
    // Homebrew or Docker. A link then runs the next program on the PATH first.
    public let outsideNexus: Bool

    public init(server: ClientServer, outsideNexus: Bool) {
        self.server = server
        self.outsideNexus = outsideNexus
    }
}

// The server that a link of a database client uses (decision 24 of group 12). The server decides
// the package, because pg_dump refuses a server that is newer than itself. The port or the socket
// in the arguments decides first. Else the connection of the site of the folder decides. Else an
// instance decides: a running one wins, then the package of the name of the client, then the
// newest version. The server of a workspace counts only by its port or for its own folder.
public enum ClientServers {
    public static func choose(for tool: ProjectTool, named: ToolServer?, site: [SiteServer], servers: [ClientServer]) -> ClientChoice? {
        guard let packages = tool.serverPackages else {
            return nil
        }

        func rank(_ server: ClientServer) -> Int {
            packages.firstIndex(of: server.package) ?? packages.count
        }

        let ranked = servers.filter { packages.contains($0.package) }.sorted { first, second in
            if first.running != second.running {
                return first.running
            }

            if rank(first) != rank(second) {
                return rank(first) < rank(second)
            }

            return VersionLine.isOlder(second.line, than: first.line)
        }

        let instance = ranked.first { !$0.inWorkspace } ?? ranked.first

        if let named {
            let socket = named.socket.map(standardized)
            let server = ranked.first { $0.port == named.port } ?? ranked.first { server in socket != nil && server.socket.map(standardized) == socket }

            return server.map { ClientChoice(server: $0, outsideNexus: false) } ?? instance.map { ClientChoice(server: $0, outsideNexus: true) }
        }

        for connection in site {
            if let server = ranked.first(where: { $0.instance == connection.instance && (connection.port == nil || $0.port == connection.port) }) {
                return ClientChoice(server: server, outsideNexus: false)
            }
        }

        return instance.map { ClientChoice(server: $0, outsideNexus: false) }
    }

    private static func standardized(_ path: String) -> String {
        URL(filePath: path).standardizedFileURL.path(percentEncoded: false)
    }
}
