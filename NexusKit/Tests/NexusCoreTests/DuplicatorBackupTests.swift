import Foundation
import Testing
@testable import NexusCore

struct DuplicatorBackupTests {
    static let folder = "dup-installer/dup_descriptors_6e4d1b7-26134041"
    static let site: Set<String> = [
        "wp-load.php", "wp-content/", "wp-content/index.php", "\(folder)/archive.txt",
        "\(folder)/orig_files/.htaccess", "\(folder)/orig_files/source_site_wpconfig", "\(folder)/orig_files/source_site_htaccess",
        "\(folder)/db_dumps/schema.sql.gz", "\(folder)/db_dumps/wp_options-h1.sql.gz",
    ]

    private func description(_ changes: [String: Any] = [:]) throws -> DuplicatorDescription {
        let values: [String: Any] = [
            "version_wp": "7.2",
            "wp_tableprefix": "shop_",
            "exportOnlyDB": false,
            "components": ["package_component_db", "package_component_core"],
            "mu_mode": 0,
            "mu_is_filtered": false,
            "dbInfo": ["dumpFiles": ["schema.sql", "wp_options-h1.sql"], "triggerList": [String]()],
            "wpInfo": ["is_multisite": false, "configs": ["realValues": ["homeUrl": "https://shop.example", "siteUrl": "https://shop.example/wp"], "defines": ["DB_CHARSET": ["value": "utf8"]]]],
        ]
        let data = try JSONSerialization.data(withJSONObject: values.merging(changes) { _, new in new })
        return try #require(DuplicatorDescription(data))
    }

    private func problem(_ description: DuplicatorDescription, _ paths: Set<String> = site) -> String? {
        guard case .problem(let problem) = DuplicatorBackup.read(description, at: DuplicatorBackup.descriptionPath(in: paths, archive: "") ?? "", paths: paths) else {
            return nil
        }

        return problem
    }

    private func found(_ description: DuplicatorDescription, _ paths: Set<String> = site) throws -> DuplicatorBackup {
        guard case .found(let backup) = DuplicatorBackup.read(description, at: DuplicatorBackup.descriptionPath(in: paths, archive: "") ?? "", paths: paths) else {
            Issue.record("There is no backup: \(problem(description, paths) ?? "")")
            throw CancellationError()
        }

        return backup
    }

    @Test func theDescriptionGivesTheValuesOfTheSite() throws {
        let description = try description()

        #expect(description.wordPressVersion == "7.2")
        #expect(description.prefix == "shop_")
        #expect(description.home == "https://shop.example")
        #expect(description.siteURL == "https://shop.example/wp")
        #expect(description.characterSet == "utf8mb4")
        #expect(!description.hasTriggers)
        #expect(DuplicatorDescription(Data("no json".utf8)) == nil)
    }

    @Test func anOlderDescriptionHasOneURL() throws {
        let description = try description(["wpInfo": [String: Any](), "url_old": "https://old.example"])

        #expect(description.home == "https://old.example")
        #expect(description.siteURL == "https://old.example")
    }

    @Test func onlyAKnownCharacterSetGoesIntoTheDump() {
        #expect(DuplicatorDescription.connectionCharacterSet("latin1") == "latin1")
        #expect(DuplicatorDescription.connectionCharacterSet("UTF8") == "utf8mb4")
        #expect(DuplicatorDescription.connectionCharacterSet("x; DROP DATABASE a") == "utf8mb4")
        #expect(DuplicatorDescription.connectionCharacterSet(nil) == "utf8mb4")
    }

    // Duplicator puts a .htaccess with "Deny from all" next to the files that it keeps.
    @Test func theFilesOfTheSiteComeFromTheFolderOfDuplicator() throws {
        let backup = try found(description())

        #expect(backup.dumps == ["\(Self.folder)/db_dumps/schema.sql.gz", "\(Self.folder)/db_dumps/wp_options-h1.sql.gz"])
        #expect(backup.config == "\(Self.folder)/orig_files/source_site_wpconfig")
        #expect(backup.htaccess == "\(Self.folder)/orig_files/source_site_htaccess")
        #expect(backup.hasCore)
        #expect(try found(description(), Self.site.filter { !$0.hasSuffix("source_site_htaccess") }).htaccess == nil)
    }

    @Test func eachOlderPlaceOfTheFilesWorks() throws {
        let description = try description(["dbInfo": [String: Any]()])
        let version14 = try found(description, ["wp-load.php", "wp-content/a.php", "dup-installer/dup-archive__1a.txt", "dup-installer/dup-database__1a.sql", "dup-wp-config-arc__1a.txt", ".htaccess__1a"])
        let version15 = try found(description, ["wp-load.php", "wp-content/a.php", "dup-installer/dup-archive__1a.txt", "dup-installer/dup-database__1a.sql", "dup-installer/original_files_1a/source_site_wpconfig"])

        #expect(version14.dumps == ["dup-installer/dup-database__1a.sql"])
        #expect(version14.config == "dup-wp-config-arc__1a.txt")
        #expect(version14.htaccess == ".htaccess__1a")
        #expect(version15.config == "dup-installer/original_files_1a/source_site_wpconfig")
        #expect(DuplicatorBackup.descriptionPath(in: ["a.php", "dup-installer/dup-archive__1a.txt"], archive: "shop.zip") == "dup-installer/dup-archive__1a.txt")
        #expect(DuplicatorBackup.descriptionPath(in: ["wp-content/dup-installer/dup-archive__1a.txt"], archive: "shop.zip") == nil)
    }

    // The site came from another server with Duplicator before, and that left its files.
    @Test func theFilesOfAnEarlierMoveStayOut() throws {
        let earlier = "dup-installer/dup_descriptors_1111111-01010101"
        let name = "20261226_shop_6e4d1b737619b13e7481_20261226134041_archive.zip"
        let paths = Self.site.union(["\(earlier)/archive.txt", "\(earlier)/orig_files/source_site_wpconfig", "\(earlier)/db_dumps/schema.sql.gz", "dup-installer/dup-database__2222222-02020202.sql"])
        let path = try #require(DuplicatorBackup.descriptionPath(in: paths, archive: name))

        guard case .found(let backup) = DuplicatorBackup.read(try description(["dbInfo": [String: Any]()]), at: path, paths: paths) else {
            Issue.record("There is no backup.")
            return
        }

        #expect(path == "\(Self.folder)/archive.txt")
        #expect(backup.dumps == ["\(Self.folder)/db_dumps/schema.sql.gz", "\(Self.folder)/db_dumps/wp_options-h1.sql.gz"])
        #expect(backup.config == "\(Self.folder)/orig_files/source_site_wpconfig")
    }

    @Test func theNameOfTheArchiveHasItsHash() {
        let path = "\(Self.folder)/archive.txt"

        #expect(DuplicatorBackup.isArchive("20261226_shop_6e4d1b737619b13e7481_20261226134041_archive.zip", of: path))
        #expect(DuplicatorBackup.isArchive("shop_6E4D1B737619b13e7481_20261226134041_archive (1).zip", of: path))
        #expect(!DuplicatorBackup.isArchive("20261226_shop_6e4d1b737619b13e7481_20261227134041_archive.zip", of: path))
        #expect(!DuplicatorBackup.isArchive("shop.zip", of: path))
    }

    @Test func aBackupThatIsNotCompleteHasAReason() throws {
        let withoutOptions = Self.site.filter { !$0.contains("wp_options") }
        let withoutDumps = Self.site.filter { !$0.contains("db_dumps") }
        let otherFolder = Set(Self.site.map { $0 == "wp-load.php" ? "wordpress/wp-load.php" : $0 })

        #expect(problem(try description(["exportOnlyDB": true])) == DuplicatorBackup.onlyDatabase)
        #expect(problem(try description(["components": ["package_component_db"]])) == DuplicatorBackup.onlyDatabase)
        #expect(problem(try description(["mu_is_filtered": true])) == DuplicatorBackup.partOfNetwork)
        #expect(problem(try description(["mu_mode": 1])) == DuplicatorBackup.network)
        #expect(problem(try description(["wpInfo": ["is_multisite": true]])) == DuplicatorBackup.network)
        #expect(problem(try description(), withoutOptions) == DuplicatorBackup.earlierBackup)
        #expect(problem(try description(), withoutDumps) == DuplicatorBackup.onlyFiles)
        #expect(problem(try description(), otherFolder) == DuplicatorBackup.otherFolders)
        #expect(problem(try description()) == nil)
    }

    @Test func triggersAreOnlyInTheDescription() throws {
        #expect(try description(["dbInfo": ["triggerList": ["wp_after_insert": ["create": "x"]]]]).hasTriggers)
        #expect(try description(["dbInfo": ["triggerList": ["x"]]]).hasTriggers)
    }

    @Test func theNameOfTheSiteComesFromTheNameOfTheArchive() {
        #expect(DuplicatorBackup.suggestedName(for: "/tmp/20261226_ltbackup_6e4d1b737619b13e7481_20261226134041_archive.zip") == "ltbackup")
        #expect(DuplicatorBackup.suggestedName(for: "/tmp/20261224_my-shop_archive (1).daf") == "my-shop")
        #expect(DuplicatorBackup.suggestedName(for: "/tmp/shop.daf") == "shop")
    }

    @Test func theFilesOfThePluginStayOut() {
        for name in ["dup-installer", ".git", "__dup__archive__index.json", "installer.php", "installer-backup.php", "20261226_shop_1a_installer-backup.php", "dup-wp-config-arc__1a.txt", ".htaccess__1a"] {
            #expect(DuplicatorBackup.isLeftOut(name), "\(name)")
        }

        for name in ["wp-content", "wp-config.php", ".htaccess", ".gitignore", "installer", "my-installer.txt"] {
            #expect(!DuplicatorBackup.isLeftOut(name), "\(name)")
        }
    }
}
