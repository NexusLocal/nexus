import Foundation
import Testing
@testable import NexusCore

struct ClientServersTests {
    private func server(_ package: String, _ line: String, port: Int, running: Bool = true, instance: String? = nil, socket: String? = nil) -> ClientServer {
        ClientServer(instance: instance ?? "\(package)-\(line)", package: package, line: line, folder: URL(filePath: "/runtimes/\(package)/\(line)"), port: port, socket: socket, running: running)
    }

    private func choose(_ tool: ProjectTool, port: Int? = nil, socket: String? = nil, site: [SiteServer] = [], servers: [ClientServer]) -> ClientChoice? {
        let named = port == nil && socket == nil ? nil : ToolServer(port: port, socket: socket)
        return ClientServers.choose(for: tool, named: named, site: site, servers: servers)
    }

    @Test func thePortInTheArgumentsDecidesThePackage() {
        let mysql = server("mysql", "8.4", port: 3306)
        let mariadb = server("mariadb", "11.8", port: 3307)

        let choice = choose(.mysql, port: 3307, servers: [mysql, mariadb])

        #expect(choice == ClientChoice(server: mariadb, outsideNexus: false))
    }

    @Test func thePortOfTheServerOfAWorkspaceGivesThePackageOfItsInstance() {
        let main = server("postgresql", "18", port: 5432)
        let newest = server("postgresql", "19", port: 5433)
        let workspace = server("postgresql", "18", port: 42001)

        let choice = choose(.pgDump, port: 42001, servers: [main, newest, workspace])

        #expect(choice?.server == workspace)
    }

    @Test func theSocketDecidesWithoutAPort() {
        let mysql = server("mysql", "8.4", port: 3306, socket: "/nexus/run/mysql-8.4.sock")
        let mariadb = server("mariadb", "11.8", port: 3307, socket: "/nexus/run/mariadb-11.8.sock")

        let choice = choose(.mysql, socket: "/nexus/run/../run/mariadb-11.8.sock", servers: [mysql, mariadb])

        #expect(choice == ClientChoice(server: mariadb, outsideNexus: false))
    }

    @Test func aPortOfAnotherServerTakesTheNextProgramFirst() {
        let mysql = server("mysql", "8.4", port: 3306)

        let choice = choose(.mysql, port: 3310, servers: [mysql])

        #expect(choice == ClientChoice(server: mysql, outsideNexus: true))
    }

    @Test func withoutAPortTheConnectionOfTheSiteDecides() {
        let mysql = server("mysql", "8.4", port: 3306)
        let mariadb = server("mariadb", "11.8", port: 3307, running: false)

        let choice = choose(.mysqldump, site: [SiteServer(instance: "mariadb-11.8", port: 3307)], servers: [mysql, mariadb])

        #expect(choice == ClientChoice(server: mariadb, outsideNexus: false))
    }

    @Test func withoutAPortAndASiteARunningServerWinsThenTheNameThenTheNewest() {
        let mysql = server("mysql", "8.4", port: 3306, running: false)
        let olderMariaDB = server("mariadb", "11.8", port: 3307)
        let newestMariaDB = server("mariadb", "12.3", port: 3308)

        #expect(choose(.mysql, servers: [mysql, olderMariaDB, newestMariaDB])?.server == newestMariaDB)
        #expect(choose(.mysql, servers: [mysql, server("mysql", "9.4", port: 3309, running: false)])?.server.line == "9.4")
        #expect(choose(.mariadb, servers: [server("mysql", "8.4", port: 3306), server("mariadb", "11.8", port: 3307)])?.server.package == "mariadb")
    }

    @Test func theServerOfAWorkspaceCountsOnlyByItsPortOrForItsFolder() {
        let mysql = server("mysql", "8.4", port: 3306, running: false)
        let workspace = ClientServer(instance: "mysql-8.4", package: "mysql", line: "8.4", folder: URL(filePath: "/runtimes/mysql/8.4"), port: 42003, running: true, inWorkspace: true)
        let mariadb = server("mariadb", "11.8", port: 3307, running: false)
        let servers = [mysql, workspace, mariadb]

        #expect(choose(.mariadb, servers: servers)?.server == mariadb)
        #expect(choose(.mariadb, port: 42003, servers: servers)?.server == workspace)
        #expect(choose(.mysql, site: [SiteServer(instance: "mysql-8.4", port: 42003)], servers: servers)?.server == workspace)
        #expect(choose(.mysql, port: 3399, servers: [workspace]) == ClientChoice(server: workspace, outsideNexus: true))
    }

    @Test func aClientWithoutAServerOfItsKindHasNoChoice() {
        #expect(choose(.psql, servers: [server("mysql", "8.4", port: 3306)]) == nil)
        #expect(choose(.php, servers: [server("mysql", "8.4", port: 3306)]) == nil)
    }

    @Test func eachClientTakesTheProgramOfThePackageOfItsServer() {
        #expect(ProjectTool.mysql.program(in: "mariadb") == "mariadb")
        #expect(ProjectTool.mariadb.program(in: "mysql") == "mysql")
        #expect(ProjectTool.mysqldump.program(in: "mariadb") == "mariadb-dump")
        #expect(ProjectTool.mariadbDump.program(in: "mysql") == "mysqldump")
        #expect(ProjectTool.mysqlcheck.program(in: "mariadb") == "mariadb-check")
        #expect(ProjectTool.mariadbCheck.program(in: "mysql") == "mysqlcheck")
        #expect(ProjectTool.pgRestore.program(in: "postgresql") == "pg_restore")
        #expect(ProjectTool.redisCLI.program(in: "redis") == "redis-cli")
    }
}
