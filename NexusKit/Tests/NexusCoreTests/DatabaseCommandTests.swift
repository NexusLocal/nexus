import Testing
@testable import NexusCore

struct DatabaseCommandTests {
    @Test(arguments: [
        (["artisan", "migrate:fresh"], "php artisan migrate:fresh"),
        (["artisan", "migrate:fresh", "--seed", "--env=testing"], "php artisan migrate:fresh"),
        (["-d", "memory_limit=1G", "/Sites/shop/artisan", "migrate:refresh", "--step=2"], "php artisan migrate:refresh"),
        (["artisan", "--env", "testing", "migrate:reset"], "php artisan migrate:reset"),
        (["./artisan", "-v", "--env=local", "db:wipe", "--force"], "php artisan db:wipe"),
        (["artisan", "mig:fre"], "php artisan migrate:fresh"),
        (["artisan", "db:w"], "php artisan db:wipe"),
    ])
    func anArtisanCommandThatEmptiesTheDatabase(arguments: [String], name: String) {
        #expect(DatabaseCommand.find(.php, arguments) == DatabaseCommand(name: name, effect: .empties))
    }

    @Test func migrateHasItsOwnSetting() {
        #expect(DatabaseCommand.find(.php, ["artisan", "migrate", "--force"]) == DatabaseCommand(name: "php artisan migrate", effect: .migrates))
    }

    @Test(arguments: [
        ["artisan"],
        ["artisan", "migrate:status"],
        ["artisan", "migrate:rollback"],
        ["artisan", "db:seed"],
        ["artisan", "make:migration", "migrate:fresh"],
        ["artisan", "migrate:fresh", "--help"],
        ["artisan", "migrate", "--pretend"],
        ["artisan", "mi"],
        ["-r", "migrate:fresh"],
        ["vendor/bin/pest", "migrate:fresh"],
        ["other/artisan-tool", "migrate:fresh"],
    ])
    func anotherCommandOfPHPSavesNothing(arguments: [String]) {
        #expect(DatabaseCommand.find(.php, arguments) == nil)
    }

    @Test(arguments: ["reset", "clean", "drop", "import"])
    func aCommandOfWPCLIThatEmptiesTheDatabase(command: String) {
        #expect(DatabaseCommand.find(.wp, ["--path=/Sites/blog", "db", command, "--yes"]) == DatabaseCommand(name: "wp db \(command)", effect: .empties))
    }

    @Test(arguments: [
        ["db", "export"],
        ["db", "query", "SELECT 1"],
        ["help", "db", "reset"],
        ["@prod", "db", "reset"],
        ["db", "reset", "--ssh=example.com"],
        ["option", "get", "siteurl"],
    ])
    func anotherCommandOfWPCLISavesNothing(arguments: [String]) {
        #expect(DatabaseCommand.find(.wp, arguments) == nil)
    }

    @Test func anotherToolSavesNothing() {
        #expect(DatabaseCommand.find(.composer, ["artisan", "migrate:fresh"]) == nil)
    }

    @Test func theEnvironmentTurnsItOff() {
        #expect(DatabaseCommand.isOff(in: ["NEXUS_RESTORE_POINT": "off"]))
        #expect(DatabaseCommand.isOff(in: ["NEXUS_RESTORE_POINT": "OFF"]))
        #expect(!DatabaseCommand.isOff(in: ["NEXUS_RESTORE_POINT": "on"]))
        #expect(!DatabaseCommand.isOff(in: [:]))
    }
}
