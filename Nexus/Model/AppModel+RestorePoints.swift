import AppKit
import NexusCore
import NexusIPC

// What the sheet "Restore points of ..." shows: one database, or the databases of a workspace.
enum RestorePointScope {
    case database(RestorePointPlace, site: String?)
    case workspace(site: String, name: String)

    var id: String {
        switch self {
        case .database(let place, _): "database-\(place.target)"
        case .workspace(let site, let name): "workspace-\(site)-\(name)"
        }
    }
}

// The work of nexusd on one database, for its row and for the sheet.
struct DatabaseWork {
    enum Kind {
        case saving
        case goingBack
        case exporting

        var title: String {
            switch self {
            case .saving: "Saving a restore point"
            case .goingBack: "Going back"
            case .exporting: "Exporting"
            }
        }

        var shortTitle: String {
            self == .saving ? "Saving" : title
        }
    }

    let kind: Kind
    let task: TaskInfo?

    var percent: String? {
        task.flatMap { $0.total == nil ? nil : $0.fraction.formatted(.percent.precision(.fractionLength(0))) }
    }

    var shortText: String {
        [kind.shortTitle, percent].compactMap(\.self).joined(separator: " ")
    }
}

// The end of the last action in the sheet. It stays until the next action or until the sheet closes.
enum RestorePointResult: Equatable {
    case wentBack(String)
    case notice(String)
    case problem(String, point: String?)
}

// nexusd gives the whole list with each change (docs/plan-database-export.md). An action goes on when
// the user closes the sheet. Its failure then shows as an alert.
extension AppModel {
    func restorePoints(of target: RestorePointTarget) -> [RestorePoint] {
        restorePoints.filter { $0.target == target }
    }

    func work(on target: RestorePointTarget) -> DatabaseWork? {
        if goingBack[target.key] != nil {
            return DatabaseWork(kind: .goingBack, task: goBackTask(of: target))
        }

        for task in tasks {
            switch task.work {
            case .goBack(_, _, target): return DatabaseWork(kind: .goingBack, task: task)
            case .saveRestorePoint(_, _, target): return DatabaseWork(kind: .saving, task: task)
            case .exportDatabase(_, target, _): return DatabaseWork(kind: .exporting, task: task)
            default: continue
            }
        }

        return nil
    }

    // nil while Nexus still saves the state of now.
    func goBackTask(of target: RestorePointTarget) -> TaskInfo? {
        tasks.first { task in
            if case .goBack(_, _, target) = task.work {
                return true
            }

            return false
        }
    }

    func saveTask(of target: RestorePointTarget) -> TaskInfo? {
        tasks.first { task in
            if case .saveRestorePoint(_, _, target) = task.work {
                return true
            }

            return false
        }
    }

    // MARK: Save, go back, keep and remove

    func saveRestorePoint(of target: RestorePointTarget, name: String? = nil, site: String?, inSheet: Bool = false) {
        guard isLive else {
            saveSampleRestorePoint(of: target, name: name)
            return
        }

        restorePointResults[target.key] = nil

        Task {
            switch await outcome(of: .saveRestorePoint(target, name: name, site: site)) {
            case .answer(.restorePointSaved(let saved)):
                await markAsSaved(target, notice: saved.point.notice)
            case .answer(.stopped), nil:
                break
            case .failure(let message):
                show(message, of: target, title: "Nexus did not save a restore point of \(target.displayName)", inSheet: inSheet)
            case .portInUse(let conflict):
                show(conflict.description, of: target, title: "Nexus did not save a restore point of \(target.displayName)", inSheet: inSheet)
            case .answer:
                break
            }
        }
    }

    private func markAsSaved(_ target: RestorePointTarget, notice: String?) async {
        if let notice {
            restorePointResults[target.key] = .notice(notice)
        }

        savedTargets.insert(target.key)
        try? await Task.sleep(for: .seconds(4))
        savedTargets.remove(target.key)
    }

    func goBack(to point: RestorePoint) {
        guard isLive else {
            goingBack[point.target.key] = point
            return
        }

        let target = point.target
        let title = "\(target.displayName) did not go back to \"\(point.name)\""
        restorePointResults[target.key] = nil
        goingBack[target.key] = point

        Task {
            let outcome = await outcome(of: .goBackToRestorePoint(id: point.id))
            goingBack[target.key] = nil

            switch outcome {
            case .answer(.wentBack(let restored)):
                wentBack(restored)
            case .answer(.stopped(let message)):
                restorePointResults[target.key] = .notice(message)
            case .failure(let message):
                show(message, of: target, title: title, inSheet: true, point: point.id)
            case .portInUse(let conflict):
                show(conflict.description, of: target, title: title, inSheet: true)
            default:
                break
            }
        }
    }

    private func wentBack(_ restored: RestoredDatabase) {
        let target = restored.point.target
        let text = [RestorePointText.wentBack(restored.point, undo: restored.undo), restored.point.notice].compactMap(\.self).joined(separator: " ")

        guard shownRestorePoints != target.key else {
            restorePointResults[target.key] = .wentBack(text)
            return
        }

        Notifier.post("\(target.displayName) went back", text, target: notificationTarget(of: target), setting: AppPreference.notifyImportDone)
    }

    func keep(_ point: RestorePoint, stays: Bool) {
        send(.keepRestorePoint(id: point.id, stays: stays), failure: "Nexus did not change \"\(point.name)\"", place: .window)
    }

    func remove(_ point: RestorePoint) {
        guard isLive else {
            restorePoints.removeAll { $0.id == point.id }
            return
        }

        restorePointResults[point.target.key] = nil

        Task {
            if case .failure(let message) = await outcome(of: .removeRestorePoint(id: point.id)) {
                show(message, of: point.target, title: "Nexus did not remove \"\(point.name)\"", inSheet: true)
            }
        }
    }

    // The sheet shows a problem itself. Without the sheet, the window shows an alert.
    private func show(_ message: String, of target: RestorePointTarget, title: String, inSheet: Bool, point: String? = nil) {
        guard inSheet, shownRestorePoints == target.key else {
            failure = ActionFailure(title: title, message: message, place: .window)
            return
        }

        restorePointResults[target.key] = .problem(message, point: point)
    }

    // A database in a workspace or in a file has no row on a service screen.
    private func notificationTarget(of target: RestorePointTarget) -> NotificationTarget {
        switch target {
        case .server(.instance(let instance), let database): .database(instance: instance, name: database)
        case .server(.workspace(let site, let name, _), _): .workspace(site: site, name: name)
        case .file(let path): .file(path: path)
        }
    }

    // MARK: The databases of a site

    // The databases of a site or of a workspace that can have restore points.
    func restorePointPlaces(host: String, workspace: String?) async -> Result<[RestorePointPlace], ImportProblem> {
        guard isLive else {
            return .success(Self.sampleRestorePointPlaces(host: host, workspace: workspace))
        }

        switch await outcome(of: .restorePointTargets(host: host, workspace: workspace)) {
        case .answer(.restorePointPlaces(let places)):
            return .success(places)
        case .failure(let message):
            return .failure(ImportProblem(message: message))
        default:
            return .failure(ImportProblem(message: "nexusd did not answer."))
        }
    }

    // MARK: Export

    // The save window is modal, as the file panel of the import is.
    func askToExport(_ place: RestorePointPlace, point: RestorePoint? = nil) {
        guard let choice = ExportPanel.ask(target: place.target, kind: place.kind, date: point?.saved ?? .now) else {
            return
        }

        export(point.map { .restorePoint(id: $0.id) } ?? .database(place.target), of: place.target, to: choice)
    }

    private func export(_ source: DatabaseExport.Source, of target: RestorePointTarget, to choice: ExportPanel.Choice) {
        let file = choice.file
        let folder = FileManager.default.displayName(atPath: file.deletingLastPathComponent().path(percentEncoded: false))

        Task {
            let title = "\(target.displayName) was not exported"

            switch await outcome(of: .exportDatabase(DatabaseExport(source: source, file: file.path(percentEncoded: false), format: choice.format))) {
            case .answer(.exported(let exported)):
                exportDone(exported, name: file.lastPathComponent, folder: folder)
            case .failure(let message):
                Notifier.post(title, message, target: notificationTarget(of: target), setting: AppPreference.notifyImportDone)
                failure = ActionFailure(title: title, message: message, place: .window)
            case .portInUse(let conflict):
                failure = ActionFailure(title: title, message: conflict.description, place: .window)
            default:
                break
            }
        }
    }

    // A file of MongoDB needs more than its name to load. So that command shows too.
    private func exportDone(_ exported: ExportedDatabase, name: String, folder: String) {
        let text = "\(name) is in \(folder)."
        Notifier.post("The export is done", [text, exported.notice].compactMap(\.self).joined(separator: " "), target: .file(path: exported.file), setting: AppPreference.notifyImportDone)

        if exported.loadCommand != nil || exported.notice != nil {
            finishedExport = FinishedExport(text: text, notice: exported.notice, loadCommand: exported.loadCommand)
        }
    }

    // MARK: Settings

    func loadRestorePointSettings() async {
        guard case .answer(.restorePointSettings(let settings)) = await outcome(of: .restorePointSettings) else {
            return
        }

        restorePointSettings = settings
    }

    // The switch shows its new state at once. nexusd gives the old one back when it refuses the change.
    func setRestorePointSettings(_ settings: RestorePointSettings) {
        restorePointSettings = settings

        send(.setRestorePointSettings(settings), failure: "The settings of the restore points did not change", place: .settings) { [weak self] succeeded in
            if !succeeded {
                Task { await self?.loadRestorePointSettings() }
            }
        }
    }
}

struct FinishedExport: Identifiable {
    let id = UUID()
    let text: String
    let notice: String?
    let loadCommand: String?
}

extension RestorePointTarget {
    // Names the database in the lists of the app.
    var key: String {
        switch self {
        case .server(.instance(let instance), let database): "\(instance) \(database)"
        case .server(.workspace(let site, let name, let instance), let database): "\(site) \(name) \(instance) \(database)"
        case .file(let path): path
        }
    }
}

// The frames "Sheet Restore Points" of nexus.pen.
extension AppModel {
    static func sampleRestorePointPlaces(host: String, workspace: String?) -> [RestorePointPlace] {
        let server: (String) -> DatabaseTarget = { instance in
            workspace.map { .workspace(site: host, name: $0, instance: instance) } ?? .instance(instance)
        }

        return [
            RestorePointPlace(target: .server(server("mysql-8.0"), database: "shop"), kind: .mysql, connection: "mysql"),
            RestorePointPlace(target: .file(path: "\(NSHomeDirectory())/Sites/shop/database/database.sqlite"), kind: nil, connection: "sqlite"),
        ]
    }

    static func sampleRestorePoints(now: Date = .now) -> [RestorePoint] {
        let target = RestorePointTarget.server(.instance("mysql-8.0"), database: "shop")
        let hour: TimeInterval = 3600
        let end = now.addingTimeInterval(7 * 24 * hour)

        return [
            RestorePoint(id: "5", number: 5, name: "Before going back", target: target, reason: .goingBack, saved: now.addingTimeInterval(-hour / 4), keptUntil: end, bytes: 158_000_000),
            RestorePoint(id: "4", number: 4, name: "Before php artisan migrate:fresh", target: target, reason: .command("php artisan migrate:fresh"), saved: now.addingTimeInterval(-hour / 2), keptUntil: end, bytes: 158_000_000),
            RestorePoint(id: "3", number: 3, name: "Before the upgrade to Laravel 13", target: target, reason: .user, saved: now.addingTimeInterval(-22 * hour), bytes: 157_000_000),
            RestorePoint(id: "2", number: 2, name: "Before the new orders table", target: target, reason: .agent(name: "Claude Code"), saved: now.addingTimeInterval(-26 * hour), keptUntil: end, bytes: 157_000_000),
            RestorePoint(id: "1", number: 1, name: "Every day", target: target, reason: .daily, saved: now.addingTimeInterval(-28 * hour), keptUntil: end, bytes: 156_000_000),
        ]
    }

    // The states of the frames, for a check of the look.
    func showSampleRestorePoints(_ state: String) -> RestorePointScope {
        let place = Self.sampleRestorePointPlaces(host: "shop.test", workspace: nil)[0]
        let points = Self.sampleRestorePoints()
        let key = place.target.key

        switch state {
        case "empty":
            restorePoints = []
        case "going-back":
            goingBack[key] = points[1]
            tasks = [TaskInfo(id: "sample", work: .goBack(id: points[1].id, name: points[1].name, target: place.target), started: .now.addingTimeInterval(-5), completed: 198_000_000, total: 430_000_000, table: "orders", tableNumber: 14, tableCount: 63)]
        case "saving":
            tasks = [TaskInfo(id: "sample", work: .saveRestorePoint(id: "6", name: "Before the upgrade to Laravel 13", target: place.target), started: .now, completed: 266_000_000, total: 430_000_000)]
        case "done":
            restorePointResults[key] = .wentBack(RestorePointText.wentBack(points[1], undo: points[0]))
        case "damaged":
            restorePointResults[key] = .problem("\(RestorePointText.damagedFile) Nothing changed in shop.", point: points[1].id)
        case "full":
            restorePointResults[key] = .problem("\(RestorePointText.notEnoughSpace) The restore point needs about 2.8 GB, and 1.1 GB is free.", point: nil)
        case "workspace":
            return .workspace(site: "shop.test", name: "ticket-123")
        default:
            break
        }

        return .database(place, site: "shop.test")
    }

    private func saveSampleRestorePoint(of target: RestorePointTarget, name: String?) {
        let number = (restorePoints(of: target).map(\.number).max() ?? 0) + 1
        restorePoints.insert(RestorePoint(id: UUID().uuidString, number: number, name: name ?? "Restore point", target: target, reason: .user, saved: .now, bytes: 158_000_000), at: 0)
        Task { await markAsSaved(target, notice: nil) }
    }
}
