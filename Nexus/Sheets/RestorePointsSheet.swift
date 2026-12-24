import NexusCore
import NexusIPC
import SwiftUI

// The restore points of a database, or of the databases of a workspace. The design is "Sheet Restore
// Points" in nexus.pen, with the states Empty, Going back and States, and the two alerts.
struct RestorePointsSheet: View {
    private static let longestList: CGFloat = 340

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let scope: RestorePointScope

    @State private var places: [RestorePointPlace]?
    @State private var placesProblem: String?
    @State private var chosen: String?
    @State private var name = ""
    @State private var goesBackTo: RestorePoint?
    @State private var removes: RestorePoint?
    @State private var errorReport: ErrorReport?
    @State private var listHeight: CGFloat = 0

    private var place: RestorePointPlace? {
        if case .database(let place, _) = scope {
            return place
        }

        return places?.first { $0.target.key == chosen } ?? places?.first
    }

    private var site: String? {
        switch scope {
        case .database(_, let site): site
        case .workspace(let site, _): site
        }
    }

    private var isWorkspace: Bool {
        if case .workspace = scope {
            return true
        }

        return false
    }

    private var title: String {
        switch scope {
        case .database(let place, _): "Restore points of \(place.target.displayName)"
        case .workspace(_, let name): "Restore points of \(name)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            if let place {
                if let point = model.goingBack[place.target.key] {
                    GoingBackView(point: point, site: site) { dismiss() }
                } else {
                    list(of: place)
                }
            } else {
                withoutDatabase
            }
        }
        .padding(20)
        .frame(width: 600)
        .task {
            await loadPlaces()
        }
        .onChange(of: place?.target.key, initial: true) { _, key in
            model.shownRestorePoints = key
        }
        .onDisappear {
            if let key = model.shownRestorePoints {
                model.restorePointResults[key] = nil
            }

            model.shownRestorePoints = nil
        }
        .alert("Go back to \"\(goesBackTo?.name ?? "")\"?", isPresented: isPresented($goesBackTo), presenting: goesBackTo) { point in
            Button("Go back") {
                model.goBack(to: point)
            }
            Button("Cancel", role: .cancel) {}
        } message: { point in
            Text("\(RestorePointText.question(point)) Nexus saves the state of now first, so you can undo this.")
        }
        .alert("Remove \"\(removes?.name ?? "")\"?", isPresented: isPresented($removes), presenting: removes) { point in
            Button("Remove", role: .destructive) {
                model.remove(point)
            }
            Button("Cancel", role: .cancel) {}
        } message: { point in
            Text("You cannot go back to this state of \(point.target.displayName) after this. The database does not change.")
        }
        .sheet(item: $errorReport) { report in
            ErrorDetailsSheet(report: report)
        }
    }

    private func isPresented(_ point: Binding<RestorePoint?>) -> Binding<Bool> {
        Binding(get: { point.wrappedValue != nil }, set: { if !$0 { point.wrappedValue = nil } })
    }

    // MARK: The list

    @ViewBuilder
    private func list(of place: RestorePointPlace) -> some View {
        let points = model.restorePoints(of: place.target)
        let work = model.work(on: place.target)

        Text("A restore point is a copy of this database at one moment. Before Nexus goes back to one, it saves the state of now. So you can always undo it.")
            .noteText()

        if let places, places.count > 1 {
            databasePicker(places, chosen: place)
        }

        HStack {
            TextField("Name", text: $name, prompt: Text("Name, for example Before the upgrade"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)

            Button("Save restore point") {
                model.saveRestorePoint(of: place.target, name: name.isEmpty ? nil : name, site: site, inSheet: true)
                name = ""
            }
            .keyboardShortcut(name.isEmpty ? nil : .defaultAction)
            .disabled(work != nil && work?.kind != .exporting)
        }

        if let result = model.restorePointResults[place.target.key] {
            RestorePointResultRow(result: result, removes: { id in removes = points.first { $0.id == id } }, showDetails: { errorReport = $0 })
        }

        let saving = savingName(place.target, points: points)

        if points.isEmpty, saving == nil {
            emptyText
        } else {
            rows(points, of: place, saving: saving)
        }

        if !isWorkspace {
            Text("Nexus also saves a restore point by itself before a command that empties the database. Settings > Databases has the choices.")
                .noteText()
        }

        HStack {
            if !points.isEmpty {
                Text(Self.summary(points))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Done") {
                dismiss()
            }
            .keyboardShortcut(name.isEmpty ? .defaultAction : nil)
        }
        .padding(.top, 6)
    }

    // A small database has no restore point in the list until its file is complete.
    private func savingName(_ target: RestorePointTarget, points: [RestorePoint]) -> String? {
        guard case .saveRestorePoint(let id, let name, _) = model.saveTask(of: target)?.work, !points.contains(where: { $0.id == id }) else {
            return nil
        }

        return name
    }

    private func rows(_ points: [RestorePoint], of place: RestorePointPlace, saving: String?) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                if let saving {
                    SavingRow(name: saving, task: model.saveTask(of: place.target))
                }

                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    if index > 0 || saving != nil {
                        Divider()
                    }

                    RestorePointRow(point: point, place: place, goBack: { goesBackTo = point }, remove: { removes = point })
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
        }
        .frame(height: min(listHeight, Self.longestList))
        .scrollBounceBehavior(.basedOnSize)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }

    private var emptyText: some View {
        VStack(spacing: 6) {
            Text("There are no restore points yet")
                .fontWeight(.medium)

            Text(isWorkspace
                ? "Save one before you try something."
                : "Save one before you try something. Nexus also saves one by itself before a command that empties the database, for example php artisan migrate:fresh.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }

    private static func summary(_ points: [RestorePoint]) -> String {
        let bytes = RestorePointList(points: points).bytes
        let count = Count.text(points.count, "restore point")
        return bytes > 0 ? "\(count) · \(bytes.formatted(.byteCount(style: .file)))" : count
    }

    // MARK: A workspace

    private func databasePicker(_ places: [RestorePointPlace], chosen place: RestorePointPlace) -> some View {
        LabeledContent("Database") {
            Picker("Database", selection: Binding(get: { place.target.key }, set: { chosen = $0 })) {
                ForEach(places, id: \.target.key) { place in
                    Text(model.label(of: place)).tag(place.target.key)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }

    @ViewBuilder
    private var withoutDatabase: some View {
        if let placesProblem {
            FailureLabel(message: placesProblem) { errorReport = $0 }
        } else if places == nil {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            Text("This workspace has no database that can have restore points.")
                .noteText()
        }

        HStack {
            Spacer()

            Button("Done") {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 6)
    }

    private func loadPlaces() async {
        guard case .workspace(let site, let name) = scope else {
            return
        }

        switch await model.restorePointPlaces(host: site, workspace: name) {
        case .success(let found): places = found
        case .failure(let problem): placesProblem = problem.message
        }
    }
}

// MARK: The rows

private struct RestorePointRow: View {
    @Environment(AppModel.self) private var model
    let point: RestorePoint
    let place: RestorePointPlace
    let goBack: () -> Void
    let remove: () -> Void

    private var writeTask: TaskInfo? {
        model.tasks.first { task in
            if case .saveRestorePoint(point.id, _, _) = task.work {
                return true
            }

            return false
        }
    }

    // Nexus does not go back to another point during its work on this database.
    private var isBusy: Bool {
        model.work(on: point.target).map { $0.kind != .exporting } ?? false
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: point.reason.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(point.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .help(point.name)

                    if let notice = point.notice {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(Color.statusOrange)
                            .imageScale(.small)
                            .help(notice)
                    }
                }

                details
                    .font(.subheadline)
            }
            .layoutPriority(1)

            Spacer(minLength: 0)

            if point.state == .writing {
                ProgressView(value: writeTask?.fraction ?? 0)
                    .frame(width: 90)
            } else if let bytes = point.bytes {
                Text(bytes.formatted(.byteCount(style: .file)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button("Go back…", action: goBack)
                .disabled(point.state != .ready || isBusy)

            menu
                .disabled(point.state == .writing)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private var details: some View {
        switch point.state {
        case .ready:
            Text(RestorePointText.details(point))
                .foregroundStyle(.secondary)
        case .writing:
            Text("\(RestorePointText.saved(point.saved)) · Nexus still makes the file\(DatabaseWork(kind: .saving, task: writeTask).percent.map { ", \($0)" } ?? "")")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text("Nexus did not make the file. \(ErrorDetails.split(message).text)")
                .foregroundStyle(Color.orangeText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var menu: some View {
        MoreMenu {
            Toggle("Keep until I remove it", isOn: Binding(get: { point.keptUntil == nil }, set: { model.keep(point, stays: $0) }))

            Button("Export…", systemImage: "square.and.arrow.up") {
                model.askToExport(place, point: point)
            }
            .disabled(point.state != .ready)

            Divider()

            Button("Remove…", systemImage: "trash", role: .destructive, action: remove)
        }
        .rowMenuStyle()
    }
}

private struct SavingRow: View {
    let name: String
    let task: TaskInfo?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: RestorePointReason.user.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(DatabaseWork(kind: .saving, task: task).shortText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            ProgressView(value: task?.fraction ?? 0)
                .frame(width: 90)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
    }
}

private struct RestorePointResultRow: View {
    @Environment(AppModel.self) private var model
    let result: RestorePointResult
    let removes: (String) -> Void
    let showDetails: (ErrorReport) -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch result {
            case .wentBack(let text):
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Color.statusGreen)
                message(text)
            case .notice(let text):
                warningIcon
                message(text)
            case .problem(let text, let point):
                warningIcon
                MessageText(text, color: .primary, showDetails: showDetails)

                if text.hasPrefix(RestorePointText.notEnoughSpace) {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([NexusPaths.standard.restorePoints])
                    }
                } else if let point, text.hasPrefix(RestorePointText.damagedFile) {
                    Button("Remove…") {
                        removes(point)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }

    private var warningIcon: some View {
        Image(systemName: "exclamationmark.triangle")
            .foregroundStyle(Color.statusOrange)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Going back

private struct GoingBackView: View {
    @Environment(AppModel.self) private var model
    let point: RestorePoint
    let site: String?
    let close: () -> Void

    private var database: String {
        point.target.displayName
    }

    private var task: TaskInfo? {
        model.goBackTask(of: point.target) ?? model.saveTask(of: point.target)
    }

    var body: some View {
        Text("Nexus goes back to \"\(point.name)\", from \(RestorePointText.savedInSentence(point.saved)).")
            .noteText()

        ImportProgress(task: task, goesOn: "You can close this sheet. \(site ?? database) keeps its old data until this is done.")

        Text("Nexus keeps the state of now as \"\(RestorePointReason.goingBack.standardName)\". If you stop, nothing changes in \(database).")
            .noteText()

        HStack {
            Spacer()

            Button("Stop") {
                guard model.isLive else {
                    model.goingBack[point.target.key] = nil
                    return
                }

                if let task {
                    model.stopTask(task.id)
                }
            }
            .disabled(model.isLive && task == nil)

            Button("Close", action: close)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 6)
    }
}

extension RestorePointReason {
    var systemImage: String {
        switch self {
        case .user: "bookmark"
        case .agent: "sparkles"
        case .command: "terminal"
        case .goingBack: "arrow.uturn.backward"
        case .dumpImport: "square.and.arrow.down"
        case .daily: "calendar.badge.clock"
        }
    }
}

private extension View {
    func noteText() -> some View {
        font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
