import Foundation
import Testing
@testable import NexusCore

struct UpdraftSetTests {
    static let december = ["db.gz", "plugins.zip", "themes.zip", "uploads.zip", "uploads2.zip", "others.zip"].map { "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-\($0)" }
    static let november = ["db.gz", "plugins.zip"].map { "backup_2026-11-24-0310_My_Shop_aaaaaaaaaaaa-\($0)" }

    @Test func theNameOfAFileGivesItsParts() throws {
        let file = try #require(UpdraftFile(name: "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-uploads12.zip"))
        let mustUse = try #require(UpdraftFile(name: "backup_2026-12-24-0310__1a2b3c4d5e6f-mu-plugins.zip"))

        #expect(file.time == "2026-12-24-0310")
        #expect(file.site == "My_Shop")
        #expect(file.backup == "1a2b3c4d5e6f")
        #expect(file.part == "uploads")
        #expect(file.number == 12)
        #expect(file.isArchive)
        #expect(mustUse.part == "mu-plugins")
        #expect(mustUse.isArchive)
        #expect(UpdraftFile(name: "shop.zip") == nil)
        #expect(UpdraftFile(name: "log.1a2b3c4d5e6f.txt") == nil)
        #expect(UpdraftFile(name: "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-db.gz.tmp") == nil)
    }

    @Test func onlyTheFirstDatabaseIsTheOneOfWordPress() throws {
        let plain = try #require(UpdraftFile(name: "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-db.gz"))
        let encrypted = try #require(UpdraftFile(name: "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-db.gz.crypt"))
        let second = try #require(UpdraftFile(name: "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-db1.gz"))

        #expect(plain.isDatabase && !plain.isEncrypted)
        #expect(encrypted.isDatabase && encrypted.isEncrypted)
        #expect(!second.isDatabase && !second.isArchive)
    }

    @Test func aFolderGivesItsNewestCompleteBackup() throws {
        let newestWithoutDatabase = "backup_2026-12-25-0310_My_Shop_bbbbbbbbbbbb-plugins.zip"
        let (set, others) = try #require(UpdraftSet.choose(from: Self.november + Self.december + [newestWithoutDatabase, "index.html"], chosen: nil))

        #expect(set.files.map(\.backup).allSatisfy { $0 == "1a2b3c4d5e6f" })
        #expect(others == 2)
        #expect(set.problem == nil)
        #expect(set.parts == "Plugins, themes, uploads and others")
        #expect(set.suggestedName == "my-shop")
        #expect(set.archives.map(\.name).last == "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-uploads2.zip")
    }

    @Test func aChosenFileGivesItsOwnBackup() throws {
        let (set, _) = try #require(UpdraftSet.choose(from: Self.november + Self.december, chosen: Self.november[1]))

        #expect(set.database?.name == Self.november[0])
        #expect(UpdraftSet.choose(from: Self.december, chosen: "shop.zip") == nil)
    }

    @Test func aSecondDownloadCountsOnlyWithoutTheFirstOne() throws {
        let copy = "backup_2026-11-24-0310_My_Shop_aaaaaaaaaaaa-themes (1).zip"
        let first = "backup_2026-11-24-0310_My_Shop_aaaaaaaaaaaa-themes.zip"

        #expect(UpdraftSet.sets(in: Self.november + [copy])[0].archives.map(\.name).contains(copy))
        #expect(!UpdraftSet.sets(in: Self.november + [copy, first])[0].archives.map(\.name).contains(copy))
    }

    @Test func aMissingFileHasItsNameInTheProblem() {
        let withoutSecond = Self.december.filter { !$0.contains("uploads2") } + ["backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-uploads3.zip"]
        let withoutDatabase = Self.december.filter { !$0.contains("-db") }

        #expect(UpdraftSet.sets(in: withoutSecond)[0].problem == "backup_2026-12-24-0310_My_Shop_1a2b3c4d5e6f-uploads2.zip is missing. Download it from UpdraftPlus, and put it in the same folder.")
        #expect(UpdraftSet.sets(in: withoutDatabase)[0].problem == "The backup of 24 December 2026 has no database. Download the file that ends in -db.gz too, and put it in the same folder.")
        #expect(UpdraftSet.sets(in: [Self.december[0]])[0].problem == "This backup has no files of the site. Download the plugins, themes, uploads and others too, and put them in the same folder.")
    }

    @Test func aLaterFileOfABackupGoesLast() {
        let later = "backup_2026-12-25-0310_My_Shop_1a2b3c4d5e6f-plugins.zip"
        let set = UpdraftSet.sets(in: [later] + Self.december)[0]

        #expect(set.archives.last?.name == later)
        #expect(set.time == "2026-12-25-0310")
    }

    @Test func aSiteWithAFileOfUpdraftPlusIsNoBackupFolder() {
        #expect(UpdraftSet.isBackupFolder(Self.december))
        #expect(!UpdraftSet.isBackupFolder(Self.december + ["wp-content"]))
        #expect(!UpdraftSet.isBackupFolder(["photos.zip"]))
    }

    @Test func theHeaderOfTheDatabaseGivesTheValuesOfTheSite() {
        let header = UpdraftHeader("""
            # WordPress MySQL database backup
            # WordPress Version: 7.2, running on PHP 8.4.29 (), MySQL 8.4.13
            # Backup of: https://shop.example/wp
            # Home URL: https://shop.example
            # Table prefix: shop_
            # Site info: multisite=0

            CREATE TABLE `shop_options` (
            # Home URL: https://wrong.example
            """)

        #expect(header.wordPressVersion == "7.2")
        #expect(header.home == "https://shop.example")
        #expect(header.siteURL == "https://shop.example/wp")
        #expect(header.prefix == "shop_")
        #expect(!header.isNetwork)
        #expect(UpdraftHeader("# Site info: multisite=1\n").isNetwork)
    }
}
