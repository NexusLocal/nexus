import Foundation
import Testing
@testable import NexusCore

struct ToolArgumentsTests {
    private func folder(_ tool: ProjectTool, _ arguments: [String]) -> String? {
        ToolArguments.folder(of: tool, in: arguments, currentFolder: "/Users/me/")
    }

    @Test(arguments: [
        (["/Sites/shop/artisan", "boost:mcp"], "/Sites/shop/"),
        (["artisan", "migrate"], "/Users/me/"),
        (["vendor/bin/phpunit"], "/Users/me/vendor/bin/"),
        (["../shop/artisan"], "/Users/shop/"),
        (["-d", "memory_limit=1G", "/Sites/shop/artisan"], "/Sites/shop/"),
        (["-dmemory_limit=1G", "-n", "/Sites/shop/artisan"], "/Sites/shop/"),
        (["-f", "/Sites/shop/index.php"], "/Sites/shop/"),
        (["-S", "localhost:8000", "-t", "/Sites/shop/public"], "/Sites/shop/public/"),
    ])
    func phpTakesTheFolderOfItsScript(arguments: [String], expected: String) {
        #expect(folder(.php, arguments) == expected)
    }

    @Test(arguments: [["-v"], ["-r", "echo 1;"], ["-i"], ["--", "/Sites/shop/artisan"], [], ["-d", "memory_limit=1G"]])
    func phpWithoutAScriptNamesNoFolder(arguments: [String]) {
        #expect(folder(.php, arguments) == nil)
    }

    @Test(arguments: [
        (["/Sites/app/server.js"], "/Sites/app/"),
        (["-r", "dotenv/config", "/Sites/app/server.js"], "/Sites/app/"),
        (["--inspect=9229", "--", "/Sites/app/server.js"], "/Sites/app/"),
    ])
    func nodeTakesTheFolderOfItsScript(arguments: [String], expected: String) {
        #expect(folder(.node, arguments) == expected)
    }

    @Test(arguments: [["-e", "console.log(1)"], ["-v"], ["-"]])
    func nodeWithoutAScriptNamesNoFolder(arguments: [String]) {
        #expect(folder(.node, arguments) == nil)
    }

    @Test(arguments: [
        (ProjectTool.composer, ["--working-dir=/Sites/shop", "install"], "/Sites/shop/"),
        (.composer, ["install", "--working-dir", "/Sites/shop"], "/Sites/shop/"),
        (.composer, ["-d", "../shop", "install"], "/Users/shop/"),
        (.composer, ["-d/Sites/shop", "install"], "/Sites/shop/"),
        (.npm, ["--prefix", "/Sites/app", "ci"], "/Sites/app/"),
        (.npm, ["-C", "/Sites/app", "run", "dev"], "/Sites/app/"),
        (.wp, ["--path=/Sites/blog/wordpress", "option", "get", "siteurl"], "/Sites/blog/wordpress/"),
    ])
    func theWorkingFolderOfATool(tool: ProjectTool, arguments: [String], expected: String) {
        #expect(folder(tool, arguments) == expected)
    }

    @Test func theOptionsOfAScriptAfterTwoDashesDoNotCount() {
        #expect(folder(.composer, ["run", "--", "-d", "/Sites/shop"]) == nil)
        #expect(folder(.composer, ["install"]) == nil)
        #expect(folder(.wp, ["option", "get", "siteurl"]) == nil)
    }

    @Test(arguments: [
        (ProjectTool.npx, ["--prefix", "/Sites/app", "vite"], "/Sites/app/"),
        (.yarn, ["--cwd", "/Sites/app", "install"], "/Sites/app/"),
        (.pnpm, ["--dir=/Sites/app", "install"], "/Sites/app/"),
        (.pnpm, ["-C", "../app", "build"], "/Users/app/"),
    ])
    func npxYarnAndPnpmTakeTheirWorkingFolder(tool: ProjectTool, arguments: [String], expected: String) {
        #expect(folder(tool, arguments) == expected)
    }

    private func server(_ tool: ProjectTool, _ arguments: [String], _ environment: [String: String] = [:]) -> ToolServer? {
        ToolArguments.server(of: tool, in: arguments, environment: environment)
    }

    @Test(arguments: [
        (ProjectTool.mysql, ["--host=127.0.0.1", "--port=3307", "--user=root", "--database=shop"], 3307),
        (.mysql, ["-uroot", "-proot", "-P3308", "shop"], 3308),
        (.mysqldump, ["-h", "127.0.0.1", "-P", "3309", "shop"], 3309),
        (.mariadbDump, ["--port", "3310", "shop"], 3310),
        (.mysqlcheck, ["--no-defaults", "--check", "--host=127.0.0.1", "--port=3311", "shop"], 3311),
        (.mariadbCheck, ["-P3312", "shop"], 3312),
        (.psql, ["--file=schema.sql", "--host=127.0.0.1", "--port=5433", "--dbname=shop"], 5433),
        (.pgRestore, ["-p", "5434", "-d", "shop", "dump.sql"], 5434),
        (.pgDump, ["postgresql://root@127.0.0.1:5435/shop"], 5435),
        (.psql, ["--dbname=postgres://root@127.0.0.1:5436/shop"], 5436),
        (.psql, ["host=127.0.0.1 port=5437 dbname=shop"], 5437),
        (.redisCLI, ["-h", "127.0.0.1", "-p", "6380", "ping"], 6380),
        (.redisCLI, ["-u", "redis://127.0.0.1:6381/0", "ping"], 6381),
    ])
    func aDatabaseClientNamesThePortOfItsServer(tool: ProjectTool, arguments: [String], port: Int) {
        #expect(server(tool, arguments) == ToolServer(port: port, socket: nil))
    }

    @Test func theSocketOfMySQLCountsAndThePasswordIsNoPort() {
        #expect(server(.mysql, ["--socket=/tmp/nexus.sock", "--user=root", "shop"]) == ToolServer(port: nil, socket: "/tmp/nexus.sock"))
        #expect(server(.mysql, ["-uroot", "-p3307", "shop"]) == nil)
    }

    @Test func theEnvironmentCountsOnlyWithoutAServerInTheArguments() {
        #expect(server(.mysql, ["shop"], ["MYSQL_TCP_PORT": "3307"]) == ToolServer(port: 3307, socket: nil))
        #expect(server(.mysql, ["-P", "3308"], ["MYSQL_TCP_PORT": "3307"]) == ToolServer(port: 3308, socket: nil))
        #expect(server(.psql, ["shop"], ["PGPORT": "5433"]) == ToolServer(port: 5433, socket: nil))
        #expect(server(.psql, ["-p", "5434"], ["PGPORT": "5433"]) == ToolServer(port: 5434, socket: nil))
    }

    @Test func sqlOrAVariableOfPsqlIsNoConnectionString() {
        #expect(server(.psql, ["-c", "UPDATE sites SET port=5 WHERE id = 1"]) == nil)
        #expect(server(.psql, ["-v", "ON_ERROR_STOP=1", "shop"]) == nil)
        #expect(server(.psql, ["-p", "99999"]) == nil)
    }

    @Test func aToolOfASiteNamesNoServer() {
        #expect(server(.php, ["-P", "3307"]) == nil)
        #expect(server(.npm, ["--port=3307"]) == nil)
    }
}
