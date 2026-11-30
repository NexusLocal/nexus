import NexusCore
import Testing
@testable import NexusLaravel

struct LocalDatabaseConnectionsTests {
    private func connection(_ name: String, _ values: [String: ConfigValue]) -> [String: ConfigSetting] {
        Dictionary(uniqueKeysWithValues: values.map { ("database.connections.\(name).\($0.key)", ConfigSetting(value: $0.value)) })
    }

    @Test func eachLocalConnectionWithADatabaseComesWithTheDefaultFirst() {
        let parts = [
            connection("mysql_postal", ["driver": .text("mysql"), "host": .text("127.0.0.1"), "port": .text("13306"), "database": .text("postal"), "username": .text("root"), "password": .text("")]),
            connection("mysql", ["driver": .text("mysql"), "host": .text("localhost"), "port": .number(3306), "database": .text("shop"), "username": .text("root"), "password": .null]),
            connection("remote", ["driver": .text("pgsql"), "host": .text("db.example.com"), "database": .text("reports")]),
            connection("sqlite", ["driver": .text("sqlite"), "database": .text("/Code/shop/database/database.sqlite")]),
            connection("cloud", ["driver": .text("mysql"), "url": .text("mysql://root@127.0.0.1/cloud"), "database": .text("cloud")]),
            connection("empty", ["driver": .text("pgsql"), "host": .text("127.0.0.1"), "database": .text("")]),
        ]
        let settings = parts.reduce(["database.default": ConfigSetting(value: .text("mysql"))]) { $0.merging($1) { own, _ in own } }
        let configuration = LaravelConfiguration(version: "12.0.0", settings: settings, databaseConnections: ["mysql_postal", "mysql", "remote", "sqlite", "cloud", "empty"], redisConnections: [])

        let connections = LocalDatabaseConnections.of(configuration)

        #expect(connections.map(\.name) == ["mysql", "mysql_postal"])
        #expect(connections.map(\.port) == [3306, 13306])
        #expect(connections.map(\.database) == ["shop", "postal"])
        #expect(connections.first?.account == DatabaseAccount(user: "root", password: ""))
    }
}
