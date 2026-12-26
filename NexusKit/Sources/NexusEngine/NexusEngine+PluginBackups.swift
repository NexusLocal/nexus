import Foundation
import NexusCore
import NexusIPC
import NexusRuntime
import NexusSupervisor

// The backups of UpdraftPlus and Duplicator (docs/plan-more-backups.md). UpdraftPlus gives loose files,
// and Duplicator gives one archive, a .zip or a .daf file.
extension NexusEngine {
    typealias BackupAnswer = (info: BackupInfo, plan: SiteBackupPlan?)

    private static let startSize = 1 << 20

    static func updraftSet(inFolder folder: URL) -> (set: UpdraftSet, others: Int)? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return UpdraftSet.isBackupFolder(names) ? UpdraftSet.choose(from: names, chosen: nil) : nil
    }

    // Google Drive and other services give the files of a folder as one zip.
    static func zipOfUpdraftProblem(_ entries: [BackupEntry]) -> String? {
        entries.contains { UpdraftFile(name: ($0.path as NSString).lastPathComponent) != nil } ? UpdraftSet.zipOfFiles : nil
    }

    // The user chose one file. The other files of its backup are in the same folder.
    func readUpdraft(chosen file: URL, path: String, password: String?) async throws -> BackupAnswer {
        let folder = file.deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))

        guard let (set, _) = UpdraftSet.choose(from: names, chosen: file.lastPathComponent) else {
            throw RuntimeError.unsupported("\(path) does not exist.")
        }

        return try await readUpdraft(set, others: nil, folder: folder, path: path, password: password)
    }

    func readUpdraft(_ set: UpdraftSet, others: Int?, folder: URL, path: String, password: String?) async throws -> BackupAnswer {
        func answer(_ problem: String? = nil, lock: BackupPasswordCheck? = nil) -> BackupAnswer {
            (BackupInfo(path: path, format: .updraftPlus, passwordCheck: lock, suggestedName: set.suggestedName, problem: problem), nil)
        }

        guard set.problem == nil, let database = set.database else {
            return answer(set.problem)
        }

        let file = folder.appending(path: database.name)
        let size = Self.fileSize(file) ?? 0
        var start = try await Self.detached { try Self.start(of: file) }

        if database.isEncrypted {
            guard size > 0, size % Int64(BackupCipher.blockLength) == 0 else {
                return answer(DuplicatorBackup.damaged)
            }

            guard let password else {
                return answer(lock: .needed)
            }

            var cipher = UpdraftCipher(password: password)

            guard let plain = cipher.decrypt(start), UpdraftCipher.isGzip(plain) else {
                return answer(lock: .wrong)
            }

            start = plain
        }

        guard let text = Inflate.bytes(of: start, format: .gzip, size: Self.startSize), !text.isEmpty else {
            return answer(DuplicatorBackup.damaged)
        }

        let header = UpdraftHeader(String(decoding: text, as: UTF8.self))

        guard !header.isNetwork else {
            return answer(UpdraftSet.network)
        }

        let prefix = header.prefix.flatMap(Self.safePrefix) ?? "wp_"
        let url = header.home ?? header.siteURL
        let layout = BackupLayout(format: .updraftPlus, siteRoot: "", dumps: [database.name], hasCore: false, hasConfig: false, metaFile: nil)
        let info = BackupInfo(path: path, format: .updraftPlus, wordPressVersion: header.wordPressVersion, dump: database.name, dumpBytes: size, dumpDate: set.date, tablePrefix: prefix, siteURL: url, passwordCheck: database.isEncrypted ? .right : nil, parts: set.parts, otherBackups: others, suggestedName: set.suggestedName)
        let plan = SiteBackupPlan(source: folder, kind: .updraft, layout: layout, updraft: set, prefix: prefix, siteURL: url, wordPressVersion: header.wordPressVersion, dumpBytes: size, password: database.isEncrypted ? password : nil)

        return (info, plan)
    }

    private static func start(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: startSize) ?? Data()
    }

    // nil when the zip is not one of Duplicator. Duplicator leaves its files on a site that it moved. So a
    // zip of such a site, with a newer dump, is only a site with a dump.
    func readDuplicatorZip(_ source: URL, entries: [BackupEntry], archivePaths: [String: String], hasOtherDump: Bool, path: String, password: String?) async throws -> BackupAnswer? {
        let paths = Set(entries.map { BackupLayout.normalized($0.path) })
        let name = DuplicatorBackup.suggestedName(for: path)

        guard let descriptionPath = DuplicatorBackup.descriptionPath(in: paths, archive: source.lastPathComponent) else {
            return !hasOtherDump && DuplicatorBackup.isOld(paths) ? (BackupInfo(path: path, format: .duplicator, suggestedName: name, problem: DuplicatorBackup.oldVersion), nil) : nil
        }

        guard !hasOtherDump || DuplicatorBackup.isArchive(source.lastPathComponent, of: descriptionPath) else {
            return nil
        }

        let original = archivePaths[descriptionPath] ?? descriptionPath

        guard let isEncrypted = try await Self.isEncrypted(original, in: source) else {
            return (BackupInfo(path: path, format: .duplicator, suggestedName: name, problem: DuplicatorBackup.damaged), nil)
        }

        if isEncrypted, password == nil {
            return (BackupInfo(path: path, format: .duplicator, passwordCheck: .needed, suggestedName: name), nil)
        }

        let command = Command(executable: URL(filePath: "/usr/bin/tar"), arguments: ["-xOf", source.path(percentEncoded: false), original], name: "tar")

        do {
            let text = try await CommandRunner.run(command, input: isEncrypted ? password.map(Self.tarInput) : nil).standardOutput
            let plan = { SiteBackupPlan(source: source, kind: .archive, layout: $0, archivePaths: archivePaths, duplicator: $1, prefix: $2, siteURL: $3, wordPressVersion: $1.description.wordPressVersion, dumpBytes: $4, password: isEncrypted ? password : nil) }
            return Self.readDuplicator(Data(text.utf8), at: descriptionPath, entries: entries, paths: paths, path: path, isEncrypted: isEncrypted, plan: plan)
        } catch is CommandError {
            return isEncrypted
                ? (BackupInfo(path: path, format: .duplicator, passwordCheck: .wrong, suggestedName: name), nil)
                : (BackupInfo(path: path, format: .duplicator, suggestedName: name, problem: DuplicatorBackup.damaged), nil)
        }
    }

    func readDupArchive(_ source: URL, path: String, password: String?) async throws -> BackupAnswer {
        func answer(_ problem: String? = nil, lock: BackupPasswordCheck? = nil) -> BackupAnswer {
            (BackupInfo(path: path, format: .duplicator, passwordCheck: lock, suggestedName: DuplicatorBackup.suggestedName(for: path), problem: problem), nil)
        }

        let archive: DupArchive

        do {
            archive = try await Self.detached { try DupArchive(source) }
        } catch let error as RuntimeError {
            return answer(ErrorText.plain(error))
        }

        let entries = archive.entries.map { BackupEntry(path: $0.path, size: $0.size, date: $0.date) }
        let paths = Set(entries.map(\.path))

        guard let descriptionPath = DuplicatorBackup.descriptionPath(in: paths, archive: source.lastPathComponent), let entry = archive.entries.first(where: { $0.path == descriptionPath }) else {
            return answer(DuplicatorBackup.damaged)
        }

        if entry.isEncrypted {
            guard let password else {
                return answer(lock: .needed)
            }

            guard try await Self.detached({ archive.isPassword(password, of: descriptionPath) }) else {
                return answer(lock: .wrong)
            }
        }

        let key = entry.isEncrypted ? password : nil

        do {
            let description = try await Self.detached {
                var data = Data()
                try archive.read(entry, password: key) { part in
                    data.append(part)
                    return true
                }
                return data
            }
            let plan = { SiteBackupPlan(source: source, kind: .dupArchive, layout: $0, duplicator: $1, dupArchive: archive, prefix: $2, siteURL: $3, wordPressVersion: $1.description.wordPressVersion, dumpBytes: $4, password: key) }
            return Self.readDuplicator(description, at: descriptionPath, entries: entries, paths: paths, path: path, isEncrypted: entry.isEncrypted, plan: plan)
        } catch let error as RuntimeError {
            return answer(ErrorText.plain(error))
        }
    }

    private static func readDuplicator(_ json: Data, at descriptionPath: String, entries: [BackupEntry], paths: Set<String>, path: String, isEncrypted: Bool, plan: (BackupLayout, DuplicatorBackup, String?, String?, Int64) -> SiteBackupPlan) -> BackupAnswer {
        let name = DuplicatorBackup.suggestedName(for: path)
        let check: BackupPasswordCheck? = isEncrypted ? .right : nil
        let result = DuplicatorDescription(json).map { DuplicatorBackup.read($0, at: descriptionPath, paths: paths) } ?? .problem(DuplicatorBackup.damaged)

        switch result {
        case .problem(let problem):
            return (BackupInfo(path: path, format: .duplicator, passwordCheck: check, suggestedName: name, problem: problem), nil)
        case .found(let backup):
            let dumps = Set(backup.dumps)
            let dumpBytes = entries.reduce(Int64(0)) { $0 + (dumps.contains(BackupLayout.normalized($1.path)) ? $1.size : 0) }
            let hasConfig = backup.config != nil || paths.contains("wp-config.php")
            let layout = BackupLayout(format: .duplicator, siteRoot: "", dumps: backup.dumps, hasCore: backup.hasCore, hasConfig: hasConfig, metaFile: nil)
            let prefix = backup.description.prefix.flatMap(safePrefix) ?? (hasConfig ? nil : "wp_")
            let url = backup.description.home ?? backup.description.siteURL
            let info = BackupInfo(path: path, format: .duplicator, wordPressVersion: backup.description.wordPressVersion, hasCore: backup.hasCore, dumpBytes: dumpBytes, tablePrefix: prefix, siteURL: url, passwordCheck: check, suggestedName: name)

            return (info, plan(layout, backup, prefix, url, dumpBytes))
        }
    }

    // zipinfo shows the type of an encrypted file with a capital letter: Bx or T-, and else b- or tx. tar
    // without a password asks for it thousands of times. nil when zipinfo cannot read the file. zipinfo
    // also ends with an error status after a warning, for example about bytes before the first file. tar
    // reads such a zip, so only the line of the file counts.
    private static func isEncrypted(_ path: String, in archive: URL) async throws -> Bool? {
        let command = Command(executable: URL(filePath: "/usr/bin/zipinfo"), arguments: ["-s", archive.path(percentEncoded: false), path], name: "zipinfo")
        let output: String

        do {
            output = try await CommandRunner.run(command).standardOutput
        } catch CommandError.failed(_, _, let text) {
            output = text
        }

        let line = output.split(whereSeparator: \.isNewline).first { $0.hasSuffix(" \(path)") }
        let columns = line?.split(separator: " ", omittingEmptySubsequences: true) ?? []
        return columns.count > 4 ? ["T", "B"].contains(columns[4].prefix(1)) : nil
    }

    // tar reads the password from its input, because nexusd has no terminal.
    static func tarInput(_ password: String) -> Data {
        Data("\(password)\n".utf8)
    }

    // Duplicator keeps wp-config.php and .htaccess of the site in its own folder.
    static func moveDuplicatorSite(_ backup: DuplicatorBackup, from other: URL, to project: URL) throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        for item in try FileManager.default.contentsOfDirectory(atPath: other.path(percentEncoded: false)) where !DuplicatorBackup.isLeftOut(item) {
            try FileManager.default.moveItem(at: other.appending(path: item), to: project.appending(path: item))
        }

        for (source, name) in [(backup.config, "wp-config.php"), (backup.htaccess, ".htaccess")] {
            guard let source else {
                continue
            }

            let target = project.appending(path: name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: other.appending(path: source), to: target)
        }
    }

    func unpackDupArchive(_ plan: SiteBackupPlan, context: NewSiteContext, other: URL) async throws {
        guard let archive = plan.dupArchive, let backup = plan.duplicator else {
            return
        }

        let project = context.project
        Self.appendToLog("Nexus unpacks \(plan.source.lastPathComponent).\n", context.log)

        try await Self.detached {
            try archive.extract(to: other, password: plan.password) { path in
                let rootItem = path.split(separator: "/").first.map(String.init) ?? path
                return rootItem != DuplicatorBackup.folder && DuplicatorBackup.isLeftOut(rootItem)
            }
            try Self.moveDuplicatorSite(backup, from: other, to: project)
        }
    }

    // Each zip has its own folder, for example plugins/, and others.zip has the rest of wp-content.
    func unpackUpdraft(_ plan: SiteBackupPlan, context: NewSiteContext, other: URL) async throws {
        guard let set = plan.updraft else {
            return
        }

        let content = context.project.appending(path: "wp-content", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)

        for archive in set.archives {
            let file = plan.source.appending(path: archive.name).path(percentEncoded: false)
            let command = Command(executable: URL(filePath: "/usr/bin/tar"), arguments: ["-xf", file, "-C", content.path(percentEncoded: false)], name: "tar")
            try await runLogged(command, display: "tar -xf \(archive.name)", context: context)
            // The list of files of a backup that a paid version changed later.
            try? FileManager.default.removeItem(at: content.appending(path: "updraftplus-manifest.json"))
        }

        if let database = set.database, database.isEncrypted, let password = plan.password {
            let target = other.appending(path: Self.decryptedName(database.name))
            Self.appendToLog("Nexus decrypts \(database.name).\n", context.log)
            try await Self.decryptUpdraft(plan.source.appending(path: database.name), to: target, password: password)
        }
    }

    static func decryptedName(_ name: String) -> String {
        name.lowercased().hasSuffix(".crypt") ? String(name.dropLast(".crypt".count)) : name
    }

    static func decryptUpdraft(_ source: URL, to target: URL, password: String) async throws {
        let padding = try await detached {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }

            guard FileManager.default.createFile(atPath: target.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw RuntimeError.unsupported("Nexus cannot write \(target.path(percentEncoded: false)).")
            }

            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var cipher = UpdraftCipher(password: password)
            var end = Data()

            while let part = try input.read(upToCount: startSize), !part.isEmpty {
                try Task.checkCancellation()

                guard let plain = cipher.decrypt(part) else {
                    throw RuntimeError.unsupported(DuplicatorBackup.damaged)
                }

                try output.write(contentsOf: plain)
                end = Data(plain.suffix(BackupCipher.blockLength))
            }

            let padding = Data(end.suffix(UpdraftCipher.paddingLength(of: end)))

            if !padding.isEmpty {
                try output.truncate(atOffset: try output.seekToEnd() - UInt64(padding.count))
            }

            return padding
        }

        // The last bytes of a file without padding can look like padding. gzip then finds that its file
        // is not complete.
        let test = Command(executable: URL(filePath: "/usr/bin/gzip"), arguments: ["-t", target.path(percentEncoded: false)], name: "gzip")

        guard !padding.isEmpty, (try? await CommandRunner.run(test)) == nil else {
            return
        }

        try Task.checkCancellation()
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        try output.seekToEnd()
        try output.write(contentsOf: padding)
    }

    // The values of the live server in the wp-config.php of a backup. An error of WP-CLI stops nothing,
    // because each import worked without this step before.
    func removeServerConstants(wpCLI: ToolCommand, context: NewSiteContext) async throws {
        let path = "--path=\(context.project.path(percentEncoded: false))"
        let file = context.project.appending(path: "wp-config.php")
        let list = ["config", "list", "--format=json", path]

        guard let original = try? Data(contentsOf: file), let values = ServerConstants.values(in: try await wpOutput(list, display: "wp config list", wpCLI: wpCLI, context: context) ?? "") else {
            return
        }

        // PHP gives a path in the project with or without symbolic links.
        let project = [RealPath.of(context.project), RealPath.trimmed(context.project.path(percentEncoded: false))]
        let changes = ServerConstants.changes(values, config: String(decoding: original, as: UTF8.self), url: context.url) { place in
            FileManager.default.fileExists(atPath: place) || project.contains { RealPath.contains($0, place) }
        }
        var done: [ServerConstants.Change] = []

        for change in changes {
            let work = change.code.map { ["set", change.name, $0, "--raw"] } ?? ["delete", change.name]

            if try await wpOutput(["config"] + work + ["--type=constant", path], display: "wp config \(work.joined(separator: " "))", wpCLI: wpCLI, context: context) != nil {
                done.append(change)
            }
        }

        guard !done.isEmpty else {
            return
        }

        // A file that wp-config.php loads can still need an old value.
        guard ServerConstants.values(in: try await wpOutput(list, display: "wp config list", wpCLI: wpCLI, context: context) ?? "") != nil else {
            Self.appendToLog("PHP cannot read wp-config.php after these changes. So Nexus puts the old file back.\n", context.log)
            try original.write(to: file)
            return
        }

        context.notes.add(ServerConstants.message(done))
    }

    // A repository of the site takes a folder with a repository of its own as a link without its files. A
    // plugin or a theme can have one.
    static func removeInnerRepositories(in project: URL) throws {
        let root = project.path(percentEncoded: false)

        guard let enumerator = FileManager.default.enumerator(atPath: root) else {
            return
        }

        while let relative = enumerator.nextObject() as? String {
            guard (relative as NSString).lastPathComponent == ".git", relative != ".git" else {
                continue
            }

            enumerator.skipDescendants()
            try FileManager.default.removeItem(at: project.appending(path: relative))
        }
    }

    private static let backupPlugins = ["updraftplus": "UpdraftPlus", "duplicator": "Duplicator", "duplicator-pro": "Duplicator Pro"]
    private static let backupPluginSeparator = "@@nexus-backup-plugins@@"

    // The database has the schedule and the login for the backups of the live site. With its plugin on,
    // a copy can upload its own backups there and delete old ones.
    func turnOffBackupPlugins(wpCLI: ToolCommand, context: NewSiteContext) async throws {
        let folders = Self.backupPlugins.keys.sorted().map { "'\($0)'" }.joined(separator: ", ")
        let source = """
            require_once ABSPATH . 'wp-admin/includes/plugin.php';
            $off = [];
            foreach (is_multisite() ? get_sites(['fields' => 'ids', 'number' => 0]) : [0] as $site) {
                if ($site) { switch_to_blog($site); }
                $active = array_merge(array_values((array) get_option('active_plugins', [])), is_multisite() ? array_keys((array) get_site_option('active_sitewide_plugins', [])) : []);
                $found = array_values(array_filter($active, function ($file) { return in_array(explode('/', (string) $file)[0], [\(folders)], true); }));
                deactivate_plugins($found, true);
                $off = array_merge($off, $found);
                if ($site) { restore_current_blog(); }
            }
            echo '\(Self.backupPluginSeparator)', implode(',', array_unique(array_map(function ($file) { return explode('/', $file)[0]; }, $off))), '\(Self.backupPluginSeparator)';
            """
        let path = "--path=\(context.project.path(percentEncoded: false))"
        let output = try await wpOutput(["eval", source, "--skip-plugins", "--skip-themes", path], display: "wp eval, to turn off UpdraftPlus and Duplicator", wpCLI: wpCLI, context: context)
        let parts = output?.components(separatedBy: Self.backupPluginSeparator) ?? []

        guard parts.count >= 3 else {
            context.notes.add("Nexus could not check if a backup plugin is on. A copy with UpdraftPlus or Duplicator on can upload its own backups to the storage of the live site. Turn such a plugin off in wp-admin.")
            return
        }

        context.notes.pluginsOff = parts[parts.count - 2].split(separator: ",").compactMap { Self.backupPlugins[String($0)] }
    }

    // nil when WP-CLI fails. The log has the reason.
    private func wpOutput(_ arguments: [String], display: String, wpCLI: ToolCommand, context: NewSiteContext) async throws -> String? {
        let environment = context.environment.merging(wpCLI.environment) { _, new in new }
        let command = Command(executable: URL(filePath: wpCLI.executable), arguments: wpCLI.arguments + arguments, environment: environment, workingDirectory: context.work, name: "WP-CLI")
        Self.appendToLog("$ \(display)\n", context.log)

        do {
            return try await CommandRunner.run(command).standardOutput
        } catch let error as CommandError {
            Self.appendToLog("\(ErrorText.plain(error))\n", context.log)
            return nil
        }
    }
}
