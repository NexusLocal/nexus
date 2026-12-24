import AppKit
import NexusCore
import NexusIPC
import NexusRuntime

// The Packages screen, the tasks of nexusd and the import of a database (part 6f).
extension AppModel {
    // A note shows when the security fixes end within this time, and after they ended (D12).
    static let securityNoteMonths = 6

    // The update check runs at launch, once a day and on a click. Without the automatic check
    // on the Packages screen, it runs only on a click and when the Packages screen opens for the
    // first time.
    func watchPackageUpdates() {
        Task { [weak self] in
            repeat {
                if AppPreference.isOn(AppPreference.checkPackageUpdates) {
                    await self?.checkPackages()
                }
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            } while self != nil
        }
    }

    func checkPackages() async {
        guard isLive, !checkingPackages else {
            return
        }

        checkingPackages = true
        lastPackageCheck = .now
        defer {
            checkingPackages = false
            restartOldNexusd()
        }

        switch await outcome(of: .available) {
        case .answer(.available(let packages)):
            manifestPackages = packages
            packagesProblem = nil
            packagesChecked = Date.now.clockTime
        case .failure(let message):
            packagesProblem = message
        default:
            break
        }

        await loadInstalledRuntimes()
        checkedUpdates = packages.filter(\.hasUpdate)

        if AppPreference.isOn(AppPreference.installPackageUpdates) {
            installUpdates()
        }
    }

    // A click during an automatic check shows the result of that check.
    func checkPackagesOnClick() {
        guard isLive else {
            return
        }

        showsPackageCheck = true
        Task { await checkPackages() }
    }

    // An update of a running service starts it again (part 6f).
    // Right after an update of the app, the nexusd of the old version still runs for some seconds.
    // It takes no install. So the automatic updates wait for the new nexusd and then run, instead
    // of an alert for each package.
    func installUpdates() {
        guard !waitsForNewNexusd else {
            updatesWaitForNewNexusd = true
            ActivityTracker.log.write("request", "the automatic package updates wait for the new nexusd")
            return
        }

        for package in packages where package.hasUpdate {
            install(package)
        }
    }

    func installUpdatesThatWaited() {
        guard updatesWaitForNewNexusd, !waitsForNewNexusd else {
            return
        }

        updatesWaitForNewNexusd = false
        Task {
            await checkPackages()
        }
    }

    var installedProblemText: String? {
        installedProblem.map { "Nexus cannot read the installed packages. \($0)" }
    }

    func loadInstalledRuntimes() async {
        switch await outcome(of: .installed) {
        case .answer(.installed(let runtimes)):
            installedRuntimes = runtimes
            installedLoaded = true
            installedProblem = nil
            rebuildPackages()
        case .failure(let message):
            installedProblem = message
        default:
            break
        }
    }

    // One row for each version line of the manifest, and one for each installed line that the
    // manifest does not have any more.
    func rebuildPackages() {
        guard isLive else {
            return
        }

        let installed = Dictionary(installedRuntimes.map { ("\($0.name)-\($0.line)", $0) }, uniquingKeysWith: { first, _ in first })
        let offered = Set(manifestPackages.map(\.id))

        var items = manifestPackages.map { package in
            packageItem(name: package.name, line: package.line, offered: package, installed: installed[package.id])
        }

        for runtime in installedRuntimes where !offered.contains("\(runtime.name)-\(runtime.line)") {
            items.append(packageItem(name: runtime.name, line: runtime.line, offered: nil, installed: runtime))
        }

        // The MongoDB tools come with each MongoDB. Without a MongoDB their row is of no use.
        packages = items.filter { $0.package != MongoDBToolsPackage.name || $0.isInstalled || hasMongoDB }
    }

    private var hasMongoDB: Bool {
        installedRuntimes.contains { $0.name == "mongodb" }
    }

    // nginx is required, because every site runs behind it (D56). The MongoDB tools are required
    // while a MongoDB is installed. A user of only Node.js needs no PHP and no Composer. nexusd
    // refuses to remove a PHP version that a site uses.
    private func packageItem(name: String, line: String, offered: ManifestPackage?, installed: InstalledRuntime?) -> PackageItem {
        let version = installed?.version ?? offered?.version ?? ""
        let task = tasks.first { task in
            guard case .install(let taskName, let taskLine, _, _) = task.work else {
                return false
            }

            return taskName == name && taskLine == line
        }

        let state: PackageState
        if let task {
            state = .downloading(task.fraction)
        } else if startingDownloads.contains("\(name)-\(line)") {
            state = .downloading(0)
        } else if let installed, let offered, !installed.isSameBuild(as: offered) {
            state = .update(offered.version)
        } else if installed != nil {
            state = .installed
        } else {
            state = .available
        }

        var item = PackageItem(
            section: Self.packageSection(name),
            package: name,
            line: line,
            name: Self.packageName(name, line: line, version: offered?.version ?? version),
            version: version,
            state: state,
            lts: offered?.lts ?? false,
            required: name == "nginx" || name == MongoDBToolsPackage.name && hasMongoDB,
            taskID: task?.id,
            downloadSize: offered?.size
        )

        if let end = offered?.securityEndDate, let soon = Calendar.current.date(byAdding: .month, value: Self.securityNoteMonths, to: .now), end <= soon {
            item.securityEnd = offered?.securityEnd
            item.securityEnded = Date.now >= end.addingTimeInterval(24 * 60 * 60)
        }

        return item
    }

    static func packageSection(_ name: String) -> String {
        switch name {
        case "nginx", "httpd": "Webservers"
        case "php": "PHP"
        case "mysql": "MySQL"
        case "mariadb": "MariaDB"
        case "postgresql": "PostgreSQL"
        case "mongodb", MongoDBToolsPackage.name: "MongoDB"
        case "redis": "Redis"
        case "mailpit": "Mail"
        case "node", "composer", "wp-cli", "cloudflared": "Tools"
        default: "Other"
        }
    }

    static func packageTitle(_ name: String) -> String {
        switch name {
        case "nginx": "nginx"
        case "httpd": "Apache"
        case "composer": "Composer"
        case "node": "Node"
        case "mailpit": "Mailpit"
        case "wp-cli": "WP-CLI"
        case MongoDBToolsPackage.name: "MongoDB Tools"
        default: ServiceKind(package: name)?.title ?? name
        }
    }

    // Redis 8 is the newest Redis 8. So its row shows the version line of its build, for
    // example Redis 8.10. Composer, WP-CLI, Mailpit, cloudflared and the MongoDB Database Tools
    // have one version line. So their row shows only the name, and the column next to it shows the
    // version, for example 1.33.1.
    static func packageName(_ name: String, line: String, version: String = "") -> String {
        switch name {
        case "redis" where line == "8" && !version.isEmpty: "Redis \(version.split(separator: ".").prefix(2).joined(separator: "."))"
        case "composer", "wp-cli", "mailpit", "cloudflared", MongoDBToolsPackage.name: packageTitle(name)
        default: "\(packageTitle(name)) \(line)"
        }
    }

    // nginx and Apache can have more version lines, and the service uses the newest installed one.
    func package(of service: ServiceVersion) -> PackageItem? {
        let rows = packages.filter { $0.serviceID == service.id }
        return rows.first { $0.line == service.line } ?? rows.first(where: \.isInstalled)
    }

    func securityNote(of service: ServiceVersion) -> String? {
        guard let package = package(of: service), let end = package.securityEnd else {
            return service.securityNote
        }

        return package.securityEnded
            ? "\(service.name) gets no security fixes since \(end)."
            : "Security fixes of \(service.name) end on \(end)."
    }

    func availableUpdate(of service: ServiceVersion) -> String? {
        package(of: service)?.newVersion ?? service.update
    }

    func configFile(of service: ServiceVersion) -> ConfigFile? {
        let paths = NexusPaths.standard
        let file: URL
        var isYours = true

        switch service.kind {
        case .webservers:
            file = service.id == ServiceID.apache ? paths.apacheConfig : paths.nginxConfig
            isYours = false
        case .php:
            file = paths.phpConfigFolder(line: service.line).appending(path: "php.ini", directoryHint: .notDirectory)
        case .mysql, .mariadb, .postgresql, .mongodb:
            guard let kind = service.kind.databaseKind else {
                return nil
            }

            file = kind == .postgresql
                ? paths.dataFolder(service: kind.rawValue, line: service.line).appending(path: "postgresql.conf", directoryHint: .notDirectory)
                : paths.databaseConfig(kind, line: service.line)
        case .redis:
            file = paths.redisConfig(line: service.line)
        case .mail, .dns:
            return nil
        }

        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            return nil
        }

        return ConfigFile(url: file, isYours: isYours)
    }

    func open(_ file: ConfigFile) {
        openInEditor(file.url.path(percentEncoded: false))
    }

    // PostgreSQL and Redis keep their settings in another place, so they have no folder here.
    func configFolder(of service: ServiceVersion) -> URL? {
        let path: String

        switch service.kind {
        case .webservers: path = service.id
        case .php, .mysql, .mariadb, .mongodb: path = "\(service.kind.rawValue)/\(service.line)"
        case .postgresql, .redis, .mail, .dns: return nil
        }

        let folder = NexusPaths.standard.config.appending(path: path, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) ? folder : nil
    }

    // An update is an install of the newest build of an installed version line. nexusd starts
    // a service that runs again after the update.
    func install(_ package: PackageItem, from place: ActionPlace = .window) {
        let key = package.id
        let failure = package.isInstalled ? "\(package.name) did not update" : "\(package.name) did not install"
        startingDownloads.insert(key)
        rebuildPackages()

        Task {
            if await perform(.install(name: package.package, line: package.line), failure: failure, place: place) == nil {
                forgetPendingStart(of: package)
            }

            startingDownloads.remove(key)
            await loadInstalledRuntimes()
            restartOldNexusd()
        }
    }

    func remove(_ package: PackageItem) {
        Task {
            await perform(.remove(name: package.package, line: package.line), failure: "\(package.name) was not removed", place: .window)
            await loadInstalledRuntimes()
        }
    }

    func stopTask(_ id: String) {
        send(.stopTask(id: id), failure: "The task did not stop", place: .window)
    }

    func showPackagesFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([NexusPaths.standard.runtimes])
    }

    // The tasks of nexusd give the activities and the progress of the package rows.
    // A download from the command line ends without an answer to the app. Node has no service
    // either. So the end of a download loads the installed runtimes again. The rows of the
    // packages change only with a download, not with each step of a database copy.
    func show(_ list: TaskList) {
        let installTasks = list.tasks.filter(\.isInstall)
        let rowsChange = installTasks != tasks.filter(\.isInstall)
        let ended = Self.downloads(in: tasks).subtracting(Self.downloads(in: list.tasks))
        tasks = list.tasks
        keepHerdMoveTask(from: list)
        activities = list.tasks.map { task in
            ActivityItem(id: task.id, title: title(of: task), shortTitle: shortTitle(of: task), progress: task.fraction, taskID: task.id)
        }

        startingDownloads.subtract(Self.downloads(in: list.tasks))

        if rowsChange {
            rebuildPackages()
        }

        if !ended.isEmpty {
            Task { await loadInstalledRuntimes() }
        }
    }

    private static func downloads(in tasks: [TaskInfo]) -> Set<String> {
        Set(tasks.compactMap { task -> String? in
            guard case .install(let name, let line, _, _) = task.work else {
                return nil
            }

            return "\(name)-\(line)"
        })
    }

    private func title(of task: TaskInfo) -> String {
        switch task.work {
        case .install(let name, let line, let version, let update):
            let package = Self.packageName(name, line: line, version: version)
            return update ? "Updating \(package) to \(version)" : "Downloading \(package)"
        case .copyDatabase(let database, let instance, let name):
            let into = service(instance)?.name ?? instance
            return name == database ? "Importing \(database) into \(into)" : "Importing \(database) into \(into) as \(name)"
        case .dumpDatabase(let name, _, let workspace):
            return "Saving a dump of \(name)\(workspace.map { " of \($0)" } ?? "")"
        case .importDump(let file, let instance, let name):
            return "Loading \(file) into \(name) on \(service(instance)?.name ?? instance)"
        case .saveRestorePoint(_, let name, let target):
            return "Saving the restore point \"\(name)\" of \(target.displayName)"
        case .goBack(_, let name, let target):
            return "Going back to \"\(name)\" in \(target.displayName)"
        case .exportDatabase(let name, _, let file):
            return "Exporting \(name) to \((file as NSString).lastPathComponent)"
        case .createSite(let name, let template):
            return "Creating \(name) with \(template.displayName)"
        case .importSite(let name):
            return "Importing \(name) from a backup"
        case .moveFromHerd:
            return "Moving your sites from Herd"
        }
    }

    private func shortTitle(of task: TaskInfo) -> String {
        switch task.work {
        case .install:
            title(of: task)
        case .copyDatabase(_, _, let name):
            "Importing \(name)"
        case .dumpDatabase:
            title(of: task)
        case .importDump(_, _, let name):
            "Importing \(name)"
        case .saveRestorePoint(_, _, let target):
            "Saving \(target.displayName)"
        case .goBack(_, _, let target):
            "Going back in \(target.displayName)"
        case .exportDatabase(let name, _, _):
            "Exporting \(name)"
        case .createSite(let name, _):
            "Creating \(name)"
        case .importSite(let name):
            "Importing \(name)"
        case .moveFromHerd:
            "Moving from Herd"
        }
    }

    // The databases on the other server for the import sheet. The answer is the list, or the
    // reason why nexusd cannot read it.
    func sourceDatabases(on server: DatabaseServer, for instance: String) async -> Result<[DatabaseSize], ImportProblem> {
        switch await outcome(of: .sourceDatabases(source: server, instance: instance)) {
        case .answer(.databaseSizes(let sizes)):
            .success(sizes)
        case .failure(let message):
            .failure(ImportProblem(message: message))
        default:
            .success([])
        }
    }

    static func importKey(instance: String, name: String) -> String {
        "\(instance) \(name)"
    }

    func importTask(instance: String, name: String) -> TaskInfo? {
        tasks.first { task in
            switch task.work {
            case .copyDatabase(_, let taskInstance, let taskName), .importDump(_, let taskInstance, let taskName):
                taskInstance == instance && taskName == name
            default:
                false
            }
        }
    }

    // What nexusd finds in a dump file before the import. A problem in the file is part of the
    // answer. Only a failure of the request is a failure here.
    func inspectDump(_ inspection: DumpInspection) async -> Result<DumpInfo, ImportProblem> {
        switch await outcome(of: .inspectDump(inspection)) {
        case .answer(.dumpInfo(let info)):
            .success(info)
        case .failure(let message):
            .failure(ImportProblem(message: message))
        default:
            .failure(ImportProblem(message: "Nexus cannot read the dump file now."))
        }
    }

    // The same flow as a copy: the sheet shows the end while it is open, and an alert shows it
    // otherwise. A dump that replaced data can leave a database that is not complete. So a stop
    // with the sheet closed also shows as an alert.
    func startDumpImport(_ request: DumpImport) {
        let instance = request.target.instanceID
        let key = Self.importKey(instance: instance, name: request.name)
        let file = URL(filePath: request.file).lastPathComponent
        runningImports.insert(key)
        importResults[key] = nil
        importInSheet = key

        Task {
            let outcome = await outcome(of: .importDump(request))
            runningImports.remove(key)
            let inSheet = importInSheet == key

            switch outcome {
            case .answer(.done):
                if inSheet {
                    importInSheet = nil
                    sheet = nil
                }
                dumpImportDone(request, file: file)
            case .answer(.doneWithNotice(let message)):
                showNotice(message, of: file, key: key, inSheet: inSheet)
                dumpImportDone(request, file: file)
            case .answer(.stopped(let message)):
                if inSheet {
                    importResults[key] = .stopped(message)
                } else if request.existing != nil {
                    failure = ActionFailure(title: "The import of \(file) stopped", message: message, place: .window)
                }
            case .failure(let message):
                showDumpFailure(message, file: file, instance: instance, key: key, inSheet: inSheet)
            case .portInUse(let conflict):
                showDumpFailure(conflict.description, file: file, instance: instance, key: key, inSheet: inSheet)
            default:
                break
            }
        }
    }

    private func dumpImportDone(_ request: DumpImport, file: String) {
        let instance = request.target.instanceID

        if let service = service(instance) {
            loadDatabases(of: service)
        }

        Notifier.post("The import is done", "\(file) is in \(request.name) now.", target: .database(instance: instance, name: request.name), setting: AppPreference.notifyImportDone)
    }

    private func showDumpFailure(_ message: String, file: String, instance: String, key: String, inSheet: Bool) {
        // A click on the notification passes the alert with the same title (NotificationClicks).
        let title = "\(file) was not imported"
        Notifier.post(title, message, target: .service(id: instance), setting: AppPreference.notifyImportDone)

        guard inSheet else {
            failure = ActionFailure(title: title, message: message, place: .window)
            return
        }

        importResults[key] = .failed(message)
    }

    // The import goes on when the user closes the sheet. A failure then shows as an alert in
    // the window. A copy that the user stopped shows nothing.
    // The sheet that starts the import shows its end while the sheet is open. A success then
    // closes the sheet. A stopped copy with "Replace" can have dropped the old database. So
    // with the sheet closed, that stop shows as an alert.
    func startImport(_ copy: DatabaseCopy) {
        let key = Self.importKey(instance: copy.instance, name: copy.name ?? copy.database)
        runningImports.insert(key)
        importResults[key] = nil
        importInSheet = key

        Task {
            let outcome = await outcome(of: .copyDatabase(copy))
            runningImports.remove(key)
            let inSheet = importInSheet == key

            switch outcome {
            case .answer(.done):
                if inSheet {
                    importInSheet = nil
                    sheet = nil
                }
                copyDone(copy)
            case .answer(.doneWithNotice(let message)):
                showNotice(message, of: copy.database, key: key, inSheet: inSheet)
                copyDone(copy)
            case .answer(.stopped(let message)):
                if inSheet {
                    importResults[key] = .stopped(message)
                } else if copy.replace {
                    failure = ActionFailure(title: "The import of \(copy.database) stopped", message: message, place: .window)
                }
            case .failure(let message):
                showImportFailure(message, of: copy, key: key, inSheet: inSheet)
            case .portInUse(let conflict):
                showImportFailure(conflict.description, of: copy, key: key, inSheet: inSheet)
            default:
                break
            }
        }
    }

    private func copyDone(_ copy: DatabaseCopy) {
        let name = copy.name ?? copy.database

        if let service = service(copy.instance) {
            loadDatabases(of: service)
        }

        Notifier.post("The import is done", "\(name) is in \(service(copy.instance)?.name ?? copy.instance) now.", target: .database(instance: copy.instance, name: name), setting: AppPreference.notifyImportDone)
    }

    // The server can have changed values, and a replace can have removed objects. So an alert shows the
    // message when the sheet is closed.
    private func showNotice(_ message: String, of source: String, key: String, inSheet: Bool) {
        guard inSheet else {
            failure = ActionFailure(title: "The import of \(source) is done", message: message, place: .window)
            return
        }

        importResults[key] = .doneWithNotice(message)
    }

    private func showImportFailure(_ message: String, of copy: DatabaseCopy, key: String, inSheet: Bool) {
        // A click on the notification passes the alert with the same title (NotificationClicks).
        let title = "\(copy.database) was not imported"
        Notifier.post(title, message, target: .service(id: copy.instance), setting: AppPreference.notifyImportDone)

        guard inSheet else {
            failure = ActionFailure(title: title, message: message, place: .window)
            return
        }

        importResults[key] = .failed(message)
    }
}

enum ImportResult: Equatable {
    case failed(String)
    case stopped(String)
    // The import is done, and the sheet stays open until the user has read the message.
    case doneWithNotice(String)
}

struct ImportProblem: Error {
    let message: String
}

extension TaskInfo {
    var isInstall: Bool {
        if case .install = work {
            return true
        }

        return false
    }

    // A database copy has an estimate as its total. So it stays below 100 percent until it ends. A
    // task with steps and no total, such as a new site or the move from Herd, counts its ended steps.
    var fraction: Double {
        if let total, total > 0 {
            return min(Double(completed) / Double(total), 0.99)
        }

        guard let steps, !steps.isEmpty else {
            return 0
        }

        return min(Double(steps.filter { $0.state == .done }.count) / Double(steps.count), 0.99)
    }
}
