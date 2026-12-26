import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor
import Testing
@testable import NexusEngine

extension NexusEngineTests {
    // tar reads a password from the terminal when there is one, and then a test would wait for the user.
    // nexusd has no terminal.
    static let hasNoTerminal: Bool = {
        let terminal = open("/dev/tty", O_RDWR)

        guard terminal >= 0 else {
            return true
        }

        close(terminal)
        return false
    }()

    static let dupFiles: [DupArchiveFixture.File] = [
        .init(path: "wp-content/text.sql", data: Data((0..<60_000).map { "Row \($0) of the dump\n" }.joined().utf8)),
        .init(path: "wp-content/exact.bin", data: Data((0..<2 << 20).map { _ in UInt8.random(in: .min ... .max) })),
        .init(path: "wp-content/empty.txt", data: Data()),
        .init(path: "wp-content/</RP></F> café.txt", data: Data("a name with tags".utf8)),
        .init(path: "wp-content/read-only.php", data: Data("<?php\n".utf8), mode: "0444"),
    ]

    private func folder(_ root: URL, _ name: String) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func info(_ engine: NexusEngine, _ file: URL, password: String? = nil) async throws -> BackupInfo {
        let answer = await engine.handle(.inspectBackup(path: file.path(percentEncoded: false), password: password))

        guard case .backup(let info) = answer else {
            Issue.record("nexusd did not read the backup: \(answer)")
            throw CancellationError()
        }

        return info
    }

    @Test(arguments: [("5.0.1", nil, true), ("5.0.1", "secret", true), ("5.0.0", "secret", true), ("5.0.1", "secret", false), ("3.7.5.0", nil, true), ("1.0.0", nil, false)] as [(String, String?, Bool)])
    func eachVersionOfADafFileUnpacksToItsOriginalBytes(version: String, password: String?, isCompressed: Bool) throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try folder(root, "site")
        let file = root.appending(path: "shop.daf")
        try DupArchiveFixture.write(Self.dupFiles, folders: ["wp-content", "wp-content/no files"], to: file, version: version, password: password, isCompressed: isCompressed)

        let archive = try DupArchive(file)
        try archive.extract(to: target, password: password) { $0.hasSuffix("exact.bin") }

        #expect(archive.version == version)
        #expect(archive.isEncrypted == (password != nil))
        #expect(archive.entries.map(\.path) == ["wp-content/", "wp-content/no files/"] + Self.dupFiles.map(\.path))
        #expect(FileManager.default.fileExists(atPath: target.appending(path: "wp-content/no files").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: target.appending(path: "wp-content/exact.bin").path(percentEncoded: false)))

        for entry in Self.dupFiles where !entry.path.hasSuffix("exact.bin") {
            #expect(try Data(contentsOf: target.appending(path: entry.path)) == entry.data, "\(entry.path)")
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: target.appending(path: "wp-content/read-only.php").path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o644)
        #expect((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 == Double(DupArchiveFixture.time))

        let exact = try #require(archive.entries.first { $0.path.hasSuffix("exact.bin") })
        var data = Data()
        try archive.read(exact, password: password) { part in
            data.append(part)
            return true
        }
        #expect(data == Self.dupFiles[1].data)
    }

    @Test(arguments: ["5.0.1", "3.7.5.0"])
    func aDamagedPartOfADafFileGivesAClearError(version: String) throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try folder(root, "site")
        let file = root.appending(path: "shop.daf")
        var data = try DupArchiveFixture.data(Self.dupFiles, version: version, isCompressed: false)
        let place = try #require(data.range(of: Data("Row 30000 ".utf8)))
        data[place.lowerBound] = 0x58
        try data.write(to: file)

        let archive = try DupArchive(file)

        #expect(throws: RuntimeError.unsupported("The backup is damaged or not complete. Download it again.")) {
            try archive.extract(to: target, password: nil) { _ in false }
        }
    }

    // A cut in the middle of a tag, of a path or of the content of a file is damage. After a whole file, the
    // archive only misses the files that come later, and Nexus refuses it for that reason.
    @Test func aDafFileThatIsCutIsRefused() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let files = try DuplicatorFixture.files()
        let data = try DupArchiveFixture.data(files)
        let endsOfFiles = Set(try files.indices.map { try DupArchiveFixture.data(Array(files[..<$0])).count })
        let file = root.appending(path: "shop.daf")

        for length in 0..<data.count {
            try data.prefix(length).write(to: file)
            let problem = try await info(engine, file).problem

            if endsOfFiles.contains(length) {
                #expect(problem != nil, "\(length) of \(data.count) bytes")
            } else {
                #expect(problem == DuplicatorBackup.damaged, "\(length) of \(data.count) bytes")
            }
        }
    }

    @Test func aStopReachesTheUnpackingOfADafFile() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try folder(root, "site")
        let file = root.appending(path: "shop.daf")
        try DupArchiveFixture.write(Self.dupFiles, to: file)
        let archive = try DupArchive(file)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await NexusEngine.detached { try archive.extract(to: target, password: nil) { _ in false } }
        }

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func aPathOutsideTheFolderIsRefused() throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try folder(root, "site")
        let file = root.appending(path: "shop.daf")
        try DupArchiveFixture.write([.init(path: "wp-content/../../evil.php", data: Data("x".utf8))], to: file)

        #expect(throws: RuntimeError.unsupported("The backup has a file outside its folder: wp-content/../../evil.php")) {
            try DupArchive(file).extract(to: target, password: nil) { _ in false }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "evil.php").path(percentEncoded: false)))
    }

    @Test func aDafFileGivesTheValuesOfTheSite() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let file = root.appending(path: "20261226_shop_6e4d1b7_20261226134041_archive.daf")
        try DupArchiveFixture.write(DuplicatorFixture.files(), to: file)

        let info = try await info(engine, file)

        #expect(info.problem == nil)
        #expect(info.format == .duplicator)
        #expect(info.hasCore)
        #expect(info.wordPressVersion == "7.2")
        #expect(info.tablePrefix == "shop_")
        #expect(info.siteURL == "https://shop.example")
        #expect(info.suggestedName == "shop")
        #expect(info.passwordCheck == nil)
        #expect(info.dump == nil)
        #expect(info.dumpBytes == 83)
        #expect(await engine.lastBackupRead != nil)
    }

    @Test func aDafFileWithAPasswordOpensOnlyWithIt() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let parent = try folder(root, "Sites")
        let file = root.appending(path: "shop.daf")
        try DupArchiveFixture.write(DuplicatorFixture.files(), to: file, password: "secret")

        let locked = try await info(engine, file)
        let wrong = try await info(engine, file, password: "wrong")
        let right = try await info(engine, file, password: "secret")
        let path = file.path(percentEncoded: false)
        let withoutPassword = await engine.handle(.importSite(SiteImport(backup: path, name: "shop", parent: parent.path(percentEncoded: false))))
        let withWrongPassword = await engine.handle(.importSite(SiteImport(backup: path, name: "shop", parent: parent.path(percentEncoded: false), password: "wrong")))

        #expect(locked.passwordCheck == .needed)
        #expect(locked.siteURL == nil && locked.problem == nil)
        #expect(BackupText.format(locked) == "Duplicator, with a password")
        #expect(wrong.passwordCheck == .wrong)
        #expect(right.passwordCheck == .right)
        #expect(right.siteURL == "https://shop.example")
        #expect(await engine.lastBackupRead == nil)
        #expect(withoutPassword == .failure(message: "This backup has a password. Type the password of the backup."))
        #expect(withWrongPassword == .failure(message: "This is not the password of the backup."))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path(percentEncoded: false)).isEmpty)
    }

    private func zip(_ files: [DupArchiveFixture.File], in root: URL, name: String, password: String? = nil) async throws -> URL {
        let content = try folder(root, "content-\(UUID().uuidString)")

        for file in files {
            let target = content.appending(path: file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.data.write(to: target)
        }

        let archive = root.appending(path: name)
        let password = password.map { ["-P", $0] } ?? []
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/zip"), arguments: ["-q", "-r"] + password + [archive.path(percentEncoded: false), "."], workingDirectory: content))
        return archive
    }

    @Test func aZipOfDuplicatorGivesTheValuesOfTheSite() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let file = try await zip(DuplicatorFixture.files(), in: root, name: "shop_archive.zip")
        let onlyDatabase = try await zip(DuplicatorFixture.files(description: ["exportOnlyDB": true]), in: root, name: "database_archive.zip")
        let old = try await zip([.init(path: "installer-backup.php", data: Data("<?php".utf8)), .init(path: "dup-database__1a.sql", data: Data("x".utf8))], in: root, name: "old_archive.zip")

        let info = try await info(engine, file)

        #expect(info.problem == nil)
        #expect(info.format == .duplicator)
        #expect(info.tablePrefix == "shop_")
        #expect(info.siteURL == "https://shop.example")
        #expect(info.suggestedName == "shop")
        #expect(try await self.info(engine, onlyDatabase).problem == DuplicatorBackup.onlyDatabase)
        #expect(try await self.info(engine, old).problem == DuplicatorBackup.oldVersion)
    }

    // Duplicator leaves its files on a site that it moved to another server.
    @Test func aSiteWithTheFilesOfAnEarlierMoveIsOnlyASite() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let dump = DupArchiveFixture.File(path: "dump.sql", data: Data("CREATE TABLE `new_options` (a int);\nINSERT INTO `new_options` VALUES (1,'siteurl','https://new.example','yes'),(2,'home','https://new.example','yes');\n".utf8))
        let site = try DuplicatorFixture.files() + [dump]
        let old: [DupArchiveFixture.File] = [dump, .init(path: "wp-load.php", data: Data("<?php".utf8)), .init(path: "wp-content/a.php", data: Data("<?php".utf8)), .init(path: "installer-backup.php", data: Data("<?php".utf8))]
        let ofSite = try await zip(site, in: root, name: "site.zip")
        let ofOldSite = try await zip(old, in: root, name: "old-site.zip")
        let ofDuplicator = try await zip(site, in: root, name: "shop_6e4d1b737619b13e7481_20261226134041_archive.zip")
        let tar = root.appending(path: "site.tar.gz")
        let content = try folder(root, "unpacked")
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/tar"), arguments: ["-xf", ofSite.path(percentEncoded: false), "-C", content.path(percentEncoded: false)]))
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/tar"), arguments: ["-czf", tar.path(percentEncoded: false), "-C", content.path(percentEncoded: false), "."]))

        for file in [ofSite, ofOldSite, tar] {
            let info = try await info(engine, file)
            #expect(info.problem == nil, "\(file.lastPathComponent)")
            #expect(info.format == .folder, "\(file.lastPathComponent)")
            #expect(info.siteURL == "https://new.example", "\(file.lastPathComponent)")
        }

        let info = try await info(engine, ofDuplicator)
        #expect(info.format == .duplicator)
        #expect(info.siteURL == "https://shop.example")
    }

    // zipinfo ends with an error status after a warning, and tar reads such a zip.
    @Test func aZipWithBytesBeforeItsFirstFileStillWorks() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let whole = try await zip(DuplicatorFixture.files(), in: root, name: "shop_archive.zip")
        let file = root.appending(path: "more_archive.zip")
        try (Data("more".utf8) + Data(contentsOf: whole)).write(to: file)

        let info = try await info(engine, file)

        #expect(info.problem == nil)
        #expect(info.siteURL == "https://shop.example")
    }

    @Test func theRepositoriesInTheSiteGoAndItsOwnOneStays() throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try folder(root, "shop")

        for folder in [".git", "wp-content/plugins/a/.git", "wp-content/themes/b/c/.git"] {
            try self.folder(project, folder).appending(path: "HEAD").path(percentEncoded: false).write(to: project.appending(path: "\(folder)/HEAD"), atomically: true, encoding: .utf8)
        }

        try Data("gitdir: ../../.git/modules/d".utf8).write(to: try folder(project, "wp-content/plugins/d").appending(path: ".git"))
        try Data("x".utf8).write(to: project.appending(path: "wp-content/plugins/a/.gitignore"))

        try NexusEngine.removeInnerRepositories(in: project)

        let left = try FileManager.default.subpathsOfDirectory(atPath: project.path(percentEncoded: false)).filter { $0.contains(".git") }
        #expect(Set(left) == [".git", ".git/HEAD", "wp-content/plugins/a/.gitignore"])
    }

    @Test(.enabled(if: hasNoTerminal))
    func aZipWithAPasswordOpensOnlyWithIt() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let file = try await zip(DuplicatorFixture.files(), in: root, name: "shop_archive.zip", password: "two words")

        #expect(try await info(engine, file).passwordCheck == .needed)
        #expect(try await info(engine, file, password: "wrong").passwordCheck == .wrong)
        #expect(try await info(engine, file, password: "two words").siteURL == "https://shop.example")
        #expect(await engine.lastBackupRead == nil)
    }

    @Test func theSiteOfDuplicatorGetsItsOwnFilesBack() throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try folder(root, "other")
        let project = root.appending(path: "shop", directoryHint: .isDirectory)
        let file = root.appending(path: "shop.daf")
        try DupArchiveFixture.write(DuplicatorFixture.files(), to: file)
        let archive = try DupArchive(file)
        try archive.extract(to: other, password: nil) { _ in false }
        var description = Data()
        try archive.read(try #require(archive.entries.first { $0.path.hasSuffix("archive.txt") }), password: nil) { part in
            description.append(part)
            return true
        }

        guard case .found(let backup) = DuplicatorBackup.read(try #require(DuplicatorDescription(description)), at: "\(DuplicatorFixture.folder)/archive.txt", paths: Set(archive.entries.map(\.path))) else {
            Issue.record("There is no backup.")
            return
        }

        try NexusEngine.moveDuplicatorSite(backup, from: other, to: project)

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: project.path(percentEncoded: false))) == ["wp-load.php", "wp-content", "wp-config.php", ".htaccess"])
        #expect(try String(contentsOf: project.appending(path: ".htaccess"), encoding: .utf8) == "# the rules of the site\n")
        #expect(backup.dumps.allSatisfy { FileManager.default.fileExists(atPath: other.appending(path: $0).path(percentEncoded: false)) })
    }

    @Test func theDumpsOfDuplicatorBecomeOneTextWithItsCharacterSet() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try folder(root, "dumps")
        let first = folder.appending(path: "it's one.sql").path(percentEncoded: false)
        let second = folder.appending(path: "two.sql.gz").path(percentEncoded: false)
        try Data("SELECT 1; -- %s".utf8).write(to: URL(filePath: first))
        try Data("SELECT 2;\n".utf8).write(to: folder.appending(path: "two.sql"))
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: [folder.appending(path: "two.sql").path(percentEncoded: false)]))

        #expect(try await CommandRunner.run(NexusEngine.dumpReader([first, second], characterSet: "utf8mb4")).standardOutput == "SET NAMES utf8mb4;\nSELECT 1; -- %s\nSELECT 2;\n\n")
        #expect(try await CommandRunner.run(NexusEngine.dumpReader([first], characterSet: nil)).standardOutput == "SELECT 1; -- %s")
        await #expect(throws: CommandError.self) {
            try await CommandRunner.run(NexusEngine.dumpReader([first, "\(first).missing"], characterSet: nil))
        }
    }

    private static let updraftHeader = """
        # WordPress MySQL database backup
        # WordPress Version: 7.2, running on PHP 8.4.29 (), MySQL 8.4.13
        # Backup of: https://shop.example
        # Home URL: https://shop.example
        # Table prefix: shop_
        # Site info: multisite=0

        """

    private func updraftFile(_ part: String, day: String = "24", backup: String = "1a2b3c4d5e6f") -> String {
        "backup_2026-12-\(day)-0310_My_Shop_\(backup)-\(part)"
    }

    private func gzip(_ text: String, in root: URL) async throws -> Data {
        let file = root.appending(path: "\(UUID().uuidString).sql")
        try Data(text.utf8).write(to: file)
        try await CommandRunner.run(Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: ["-n", file.path(percentEncoded: false)]))
        return try Data(contentsOf: file.appendingPathExtension("gz"))
    }

    @Test func aFolderOfUpdraftPlusGivesItsNewestBackup() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let backups = try folder(root, "Downloads")
        let database = try await gzip(Self.updraftHeader, in: root)
        let older = try await gzip(Self.updraftHeader.replacingOccurrences(of: "shop_", with: "old_"), in: root)
        try database.write(to: backups.appending(path: updraftFile("db.gz")))
        try older.write(to: backups.appending(path: updraftFile("db.gz", day: "10", backup: "aaaaaaaaaaaa")))

        for name in [updraftFile("plugins.zip"), updraftFile("uploads.zip"), updraftFile("plugins.zip", day: "10", backup: "aaaaaaaaaaaa")] {
            try Data("zip".utf8).write(to: backups.appending(path: name))
        }

        let ofFolder = try await info(engine, backups)
        let ofFile = try await info(engine, backups.appending(path: updraftFile("plugins.zip", day: "10", backup: "aaaaaaaaaaaa")))

        #expect(ofFolder.problem == nil)
        #expect(ofFolder.format == .updraftPlus)
        #expect(!ofFolder.hasCore)
        #expect(ofFolder.wordPressVersion == "7.2")
        #expect(ofFolder.tablePrefix == "shop_")
        #expect(ofFolder.siteURL == "https://shop.example")
        #expect(ofFolder.parts == "Plugins and uploads")
        #expect(ofFolder.otherBackups == 1)
        #expect(ofFolder.dump == updraftFile("db.gz"))
        #expect(ofFolder.dumpBytes == Int64(database.count))
        #expect(BackupText.date(ofFolder) == "24 December 2026, 03:10")
        #expect(BackupText.otherBackups(ofFolder) == "This folder has 1 other backup too. To import it, choose its file that ends in -db.gz.")
        #expect(ofFile.tablePrefix == "old_")
        #expect(ofFile.otherBackups == nil)
        #expect(BackupText.date(ofFile) == "10 December 2026, 03:10")
    }

    // The sheet reads the backup again when the user downloads a file that was missing.
    @Test func aNewFileOfUpdraftPlusCountsAtOnce() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let backups = try folder(root, "Downloads")
        let database = backups.appending(path: updraftFile("db.gz"))
        try await gzip(Self.updraftHeader, in: root).write(to: database)
        let withoutFiles = try await info(engine, backups)
        try Data("zip".utf8).write(to: backups.appending(path: updraftFile("uploads2.zip")))
        let withoutFirst = try await info(engine, backups)
        try Data("zip".utf8).write(to: backups.appending(path: updraftFile("uploads.zip")))
        let complete = try await info(engine, backups)
        try await gzip(Self.updraftHeader.replacingOccurrences(of: "shop_", with: "longer_prefix_"), in: root).write(to: database)

        #expect(withoutFiles.problem == "This backup has no files of the site. Download the plugins, themes, uploads and others too, and put them in the same folder.")
        #expect(withoutFirst.problem == "\(updraftFile("uploads.zip")) is missing. Download it from UpdraftPlus, and put it in the same folder.")
        #expect(complete.tablePrefix == "shop_")
        #expect(try await info(engine, backups).tablePrefix == "longer_prefix_")
    }

    @Test func aBackupOfUpdraftPlusThatNexusCannotImportHasAReason() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let backups = try folder(root, "Downloads")
        try Data("zip".utf8).write(to: backups.appending(path: updraftFile("plugins.zip")))
        let database = backups.appending(path: updraftFile("db.gz"))
        try await gzip(Self.updraftHeader.replacingOccurrences(of: "multisite=0", with: "multisite=1"), in: root).write(to: database)
        let network = try await info(engine, backups)
        try Data("no gzip file".utf8).write(to: database)
        let damaged = try await info(engine, backups)
        let installer = root.appending(path: "installer.php")
        try Data("<?php".utf8).write(to: installer)
        let zipOfFiles = try await zip([.init(path: "drive/\(updraftFile("db.gz"))", data: Data("x".utf8)), .init(path: "drive/\(updraftFile("plugins.zip"))", data: Data("x".utf8))], in: root, name: "drive-download.zip")

        #expect(network.problem == UpdraftSet.network)
        #expect(damaged.problem == DuplicatorBackup.damaged)
        #expect(try await info(engine, installer).problem == DuplicatorBackup.installer)
        #expect(try await info(engine, zipOfFiles).problem == UpdraftSet.zipOfFiles)
    }

    private func updraftEncrypted(_ data: Data, password: String) throws -> Data {
        let missing = (16 - data.count % 16) % 16
        let key = Data(password.utf8) + Data(count: 16 - password.utf8.count)
        return try DupArchiveFixture.encrypted(data + Data(repeating: UInt8(missing), count: missing), key: key, iv: Data(count: 16), padding: false)
    }

    @Test func aDatabaseOfUpdraftPlusWithAPasswordOpensOnlyWithIt() async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try makeSiteEngine(root: root)
        let backups = try folder(root, "Downloads")
        try Data("zip".utf8).write(to: backups.appending(path: updraftFile("plugins.zip")))
        try updraftEncrypted(try await gzip(Self.updraftHeader, in: root), password: "secret").write(to: backups.appending(path: updraftFile("db.gz.crypt")))

        #expect(try await info(engine, backups).passwordCheck == .needed)
        #expect(try await info(engine, backups, password: "wrong").passwordCheck == .wrong)
        #expect(try await info(engine, backups, password: "secret").tablePrefix == "shop_")
        #expect(await engine.lastBackupRead == nil)
    }

    // A gzip file ends with the size of its text. With 16 to 32 MB its last byte is 1, and that also is the
    // padding of a file that misses one byte.
    @Test(arguments: [0, 1, 7, 15])
    func theDecryptedDatabaseHasNoPadding(missing: Int) async throws {
        let root = siteTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var original = Data()

        for length in 0..<4000 where original.isEmpty || (16 - original.count % 16) % 16 != missing {
            let words = (0..<length).map { "\($0 * 7919)" }.joined()
            original = try await gzip(words + String(repeating: "a", count: 17 << 20), in: root)
        }

        let source = root.appending(path: "db.gz.crypt")
        let target = root.appending(path: "db.gz")
        try updraftEncrypted(original, password: "secret").write(to: source)
        try await NexusEngine.decryptUpdraft(source, to: target, password: "secret")

        #expect(original.last == 1)
        #expect(try Data(contentsOf: target) == original)
    }
}
