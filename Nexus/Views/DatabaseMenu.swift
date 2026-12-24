import AppKit
import NexusCore
import NexusIPC
import SwiftUI

// The "…" menu of a database on the Site screen and on a service screen. The design is "Site Databases
// Section · Restore points" in nexus.pen. While Nexus goes back, the menu is off.
struct DatabaseMenu: View {
    @Environment(AppModel.self) private var model
    let place: RestorePointPlace
    var site: String?

    // The import of a dump needs a server.
    private var importInto: (instance: String, database: String)? {
        guard case .server(.instance(let instance), let database) = place.target else {
            return nil
        }

        return (instance, database)
    }

    private var work: DatabaseWork? {
        model.work(on: place.target)
    }

    var body: some View {
        MoreMenu {
            Button("Save restore point", systemImage: "bookmark") {
                model.saveRestorePoint(of: place.target, site: site)
            }
            .disabled(work?.kind == .saving)

            Button("Restore points…", systemImage: "clock.arrow.circlepath") {
                model.sheet = .restorePoints(.database(place, site: site))
            }

            Divider()

            if let importInto {
                Button("Import dump…", systemImage: "square.and.arrow.down") {
                    model.sheet = .importDatabase(instance: importInto.instance, dumpInto: importInto.database)
                }
            }

            Button("Export…", systemImage: "square.and.arrow.up") {
                model.askToExport(place)
            }
            .disabled(work?.kind == .exporting)
        }
        .rowMenuStyle()
        .disabled(work?.kind == .goingBack)
    }
}

// The end of a row on the Site screen: the work of Nexus on the database or its normal text, the
// buttons of the row, and the menu.
struct DatabaseRowControls<Buttons: View>: View {
    @Environment(AppModel.self) private var model
    let place: RestorePointPlace?
    let text: String
    var isWarning = false
    var site: String?
    @ViewBuilder let buttons: Buttons

    private var work: DatabaseWork? {
        place.flatMap { model.work(on: $0.target) }
    }

    var body: some View {
        HStack {
            if let work {
                status(work)
            } else if let place, model.savedTargets.contains(place.target.key) {
                Label("Restore point saved", systemImage: "checkmark")
                    .foregroundStyle(Color.greenText)
                    .rowValue()
            } else {
                HStack {
                    if isWarning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.statusOrange)
                    }

                    Text(text)
                        .foregroundStyle(isWarning ? Color.orangeText : Color.secondary)
                }
                .rowValue()
            }

            if work?.kind == .exporting, let task = work?.task {
                Button("Stop") {
                    model.stopTask(task.id)
                }
            } else {
                buttons
                    .disabled(work?.kind == .goingBack)
            }

            if let place {
                DatabaseMenu(place: place, site: site)
            }
        }
    }

    private func status(_ work: DatabaseWork) -> some View {
        HStack {
            Text(work.kind.title)

            if let percent = work.percent {
                ProgressView(value: work.task?.fraction ?? 0)
                    .frame(width: 80)
                Text(percent)
                    .monospacedDigit()
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .foregroundStyle(.secondary)
        .rowValue()
    }
}

extension View {
    // A row has no room for the title of MoreMenu, so it shows only the icon.
    func rowMenuStyle() -> some View {
        labelStyle(.iconOnly)
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
    }
}

extension AppModel {
    // "shop on MySQL 8.4", or the name of the file of SQLite.
    func label(of place: RestorePointPlace) -> String {
        guard case .server(let server, let database) = place.target else {
            return place.target.displayName
        }

        return "\(database) on \(service(server.instanceID)?.name ?? server.instanceID)"
    }
}

// The save window of an export. The design is "Save Window Export Database" in nexus.pen. A change of
// the format changes the end of the name. Nexus remembers the last format of each kind of database.
enum ExportPanel {
    struct Choice {
        let file: URL
        let format: ExportFormat
    }

    static func ask(target: RestorePointTarget, kind: DatabaseKind?, date: Date) -> Choice? {
        let formats = ExportFormat.formats(of: kind)
        let key = "exportFormat.\(kind?.rawValue ?? "sqlite")"
        let last = UserDefaults.standard.string(forKey: key).flatMap(ExportFormat.init(rawValue:))
        let panel = NSSavePanel()
        let choice = ExportFormatChoice(format: last.flatMap { formats.contains($0) ? $0 : nil } ?? formats[0])

        choice.changed = { [weak panel] old, new in
            guard let panel else {
                return
            }

            panel.nameFieldStringValue = name(panel.nameFieldStringValue, from: old, to: new)
        }

        panel.nameFieldStringValue = RestorePointText.exportName(target, format: choice.format, date: date)
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.prompt = "Export"
        panel.accessoryView = NSHostingView(rootView: ExportFormatView(choice: choice, formats: formats))

        guard panel.runModal() == .OK, let file = panel.url else {
            return nil
        }

        UserDefaults.standard.set(choice.format.rawValue, forKey: key)
        return Choice(file: file, format: choice.format)
    }

    private static func name(_ name: String, from old: ExportFormat, to new: ExportFormat) -> String {
        let end = ".\(old.fileExtension)"
        return "\(name.hasSuffix(end) ? String(name.dropLast(end.count)) : name).\(new.fileExtension)"
    }
}

@Observable
private final class ExportFormatChoice {
    @ObservationIgnored var changed: ((ExportFormat, ExportFormat) -> Void)?

    var format: ExportFormat {
        didSet {
            if format != oldValue {
                changed?(oldValue, format)
            }
        }
    }

    init(format: ExportFormat) {
        self.format = format
    }
}

private struct ExportFormatView: View {
    @Bindable var choice: ExportFormatChoice
    let formats: [ExportFormat]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if formats.count > 1 {
                Picker("Format:", selection: $choice.format) {
                    ForEach(formats, id: \.self) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .fixedSize()
            }

            Text(choice.format == .sqlite ? "The file is a normal SQLite database. It also opens without Nexus." : "This file also loads without Nexus. Load it into an empty database.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 420)
    }
}

extension View {
    // The command that loads a file of MongoDB, or what an export does not have.
    func finishedExportAlert(_ model: AppModel) -> some View {
        alert("The export is done", isPresented: Binding(get: { model.finishedExport != nil }, set: { if !$0 { model.finishedExport = nil } }), presenting: model.finishedExport) { export in
            if let command = export.loadCommand {
                Button("Copy command") {
                    copyToPasteboard(command)
                }
            }

            Button("OK", role: .cancel) {}
        } message: { export in
            Text([export.text, export.notice, export.loadCommand.map { "Load it with this command:\n\n\($0)" }].compactMap(\.self).joined(separator: " "))
        }
    }
}
