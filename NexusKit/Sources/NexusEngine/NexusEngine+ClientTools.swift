import Foundation
import NexusCore
import NexusIPC
import NexusRuntime

// The links for mysql, mysqldump, mysqlcheck, mariadb, mariadb-dump, mariadb-check, psql, pg_dump,
// pg_restore and redis-cli (decision 24 of group 12). Laravel loads a schema dump with mysql or psql, so
// its tests failed without these programs, and wp db check needs mysqlcheck. ClientServers chooses the
// server, and the program comes from the package of that server. Without a package, a link runs the next program on the PATH.
extension NexusEngine {
    func clientCommand(_ tool: ProjectTool, in place: ToolPlace, named: ToolServer?) async throws -> ToolCommand {
        let servers = await clientServers(in: place.state)
        let site = named == nil && tool != .redisCLI ? await siteServers(of: place) : []

        guard let choice = ClientServers.choose(for: tool, named: named, site: site, servers: servers) else {
            throw ToolNotInstalled(description: Self.noClientPackage(for: tool))
        }

        return ToolCommand(
            executable: choice.server.folder.appending(path: "bin/\(tool.program(in: choice.server.package))").path(percentEncoded: false),
            nextProgramFirst: choice.outsideNexus ? true : nil
        )
    }

    static func noClientPackage(for tool: ProjectTool) -> String {
        let servers = switch tool.serverPackages?.first {
        case "postgresql": "PostgreSQL"
        case "redis": "Redis"
        default: "MySQL or MariaDB"
        }

        return "Nexus has no \(servers) for \(tool.rawValue). Install one with nexus install. nexus available shows the versions."
    }

    // The instances, the servers of the workspaces and Redis. The server of a workspace has the
    // package of its instance and a port of its own.
    private func clientServers(in state: EngineState) async -> [ClientServer] {
        let databases = await databaseRuntimes().filter { $0.kind != .mongodb }
        var servers: [ClientServer] = []

        for tools in databases {
            guard let port = try? await port(of: tools) else {
                continue
            }

            let running = await supervisor.state(of: tools.id)?.isActive == true
            servers.append(ClientServer(instance: tools.id, package: tools.runtime.name, line: tools.runtime.line, folder: tools.runtime.folder, port: port, socket: socketPath(of: tools, port: port), running: running))
        }

        for record in state.worktrees.values {
            for workspace in record.workspaces {
                for server in workspace.servers where server.isComplete {
                    guard let tools = databases.first(where: { $0.id == server.instance }) else {
                        continue
                    }

                    servers.append(ClientServer(instance: server.instance, package: tools.runtime.name, line: tools.runtime.line, folder: tools.runtime.folder, port: server.port, running: workspace.runState == .running, inWorkspace: true))
                }
            }
        }

        for runtime in await serviceRuntimes() where runtime.name == "redis" {
            guard let id = catalog.serviceID(for: runtime) else {
                continue
            }

            let port = (try? await ports(for: runtime))?[id] ?? ServiceCatalog.redisStandardPort
            let running = await supervisor.state(of: id)?.isActive == true
            servers.append(ClientServer(instance: id, package: runtime.name, line: runtime.line, folder: runtime.folder, port: port, running: running))
        }

        return servers
    }

    // The connections of the site of the folder, as nexus db connection shows them. A folder in a
    // workspace gets the servers of that workspace.
    private func siteServers(of place: ToolPlace) async -> [SiteServer] {
        guard let site = place.location?.site else {
            return []
        }

        let connections = (try? await databaseConnections(host: site.host, workspace: place.workspace?.workspace.name)) ?? []

        return connections.compactMap { connection in
            connection.instance.map { SiteServer(instance: $0, port: connection.port) }
        }
    }
}
