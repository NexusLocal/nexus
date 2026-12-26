import Foundation
import NexusCore
import Testing
@testable import NexusCommands

struct ImportTests {
    @Test func aBackupOfUpdraftPlusShowsItsDateAndItsFiles() {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 3, minute: 10))
        let info = BackupInfo(path: "/tmp/backups", format: .updraftPlus, wordPressVersion: "7.2", dump: "db.gz", dumpBytes: 0, dumpDate: date, tablePrefix: "wp_", siteURL: "https://shop.example", parts: "Plugins and themes", otherBackups: 2, suggestedName: "shop")

        #expect(Import.found(info) == [
            "Format: UpdraftPlus",
            "Date: 24 December 2026, 03:10",
            "WordPress: Not in the backup. Nexus downloads 7.2.",
            "Files: Plugins and themes",
            "Dump: db.gz",
            "Table prefix: wp_",
            "Site URL: https://shop.example",
            "This folder has 2 other backups too. To import one of them, choose its file that ends in -db.gz.",
        ])
    }

    @Test func aBackupWithAPasswordShowsOnlyItsFormat() {
        for check in [BackupPasswordCheck.needed, .wrong] {
            #expect(Import.found(BackupInfo(path: "/tmp/shop.daf", format: .duplicator, passwordCheck: check, suggestedName: "shop")) == ["Format: Duplicator, with a password"])
        }

        #expect(Import.found(BackupInfo(path: "/tmp/shop.daf", format: .duplicator, passwordCheck: .right, suggestedName: "shop")).count > 1)
    }

    @Test func theCommandAsksForThePasswordOnlyWithoutAnInput() async throws {
        let command = try Import.parse(["shop.daf", "--password-stdin", "--name", "shop"])

        #expect(command.passwordStdin)
        #expect(command.backup == "shop.daf")
    }
}
