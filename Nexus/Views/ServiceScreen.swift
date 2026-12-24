import AppKit
import NexusCore
import NexusIPC
import SwiftUI

struct ServiceScreen: View {
    @Environment(AppModel.self) private var model
    @State private var restartDone: DoneMessage?
    let kind: ServiceKind

    private var versions: [ServiceVersion] {
        model.versions(of: kind)
    }

    private var selectedID: Binding<String> {
        Binding(
            get: {
                if let stored = model.selectedVersion[kind], versions.contains(where: { $0.id == stored }) {
                    return stored
                }

                return versions.first?.id ?? ""
            },
            set: { model.selectedVersion[kind] = $0 }
        )
    }

    private var selectedService: ServiceVersion? {
        model.service(selectedID.wrappedValue)
    }

    // Each event of nexusd replaces the list of services. A binding by position could then read a
    // position that no longer exists, or change another service.
    private func binding(to service: ServiceVersion) -> Binding<ServiceVersion> {
        Binding(
            get: { model.service(service.id) ?? service },
            set: { changed in
                guard let index = model.services.firstIndex(where: { $0.id == service.id }) else {
                    return
                }

                model.services[index] = changed
            }
        )
    }

    var body: some View {
        Group {
            if let selectedService {
                VStack(spacing: 0) {
                    if versions.count > 1 {
                        VersionPicker(versions: versions, selection: selectedID)
                            .padding(.top, 16)
                    }

                    // Each version gets its own form. So a field that the user did not send
                    // yet does not move to another version.
                    ServiceForm(service: binding(to: selectedService), restartDone: restartDone) {
                        restartDone = nil
                    }
                    .id(selectedService.id)
                }
            } else {
                ContentUnavailableView {
                    Label("No \(kind.title) installed", systemImage: kind.systemImage)
                } description: {
                    Text("Install a version of \(kind.title) in Packages.")
                } actions: {
                    Button("Open Packages") {
                        model.selection = .packages
                    }
                }
            }
        }
        .screenTitle(kind.title, subtitle: subtitle)
        .toolbar {
            if let selectedService {
                ServiceToolbar(model: model, service: selectedService, restarting: model.restartingServices.contains(selectedService.id)) {
                    restart(selectedService)
                }
            }
        }
        .onChange(of: selectedService?.id) {
            restartDone = nil
        }
    }

    // The button shows "Restarting…" and then the screen shows the result (design "Service Restart
    // States"). The result stays until OK or until another screen or version shows.
    private func restart(_ service: ServiceVersion) {
        restartDone = nil
        let start = ContinuousClock.now

        Task {
            let restarted = await model.restart(service)

            guard restarted, selectedService?.id == service.id else {
                return
            }

            let took = DumpedRequest.durationText((ContinuousClock.now - start) / .seconds(1))
            restartDone = DoneMessage(title: "\(service.name) runs again", message: "Nexus restarted \(service.name) at \(Date.now.clockTime). The restart took \(took).")
        }
    }

    private var subtitle: String {
        if kind == .webservers {
            return "\(versions.first?.name ?? "nginx") handles all sites"
        }

        if kind == .dns {
            return HostName.usesHostsFile(model.settings.tld)
                ? "Not used with .\(model.settings.tld)"
                : "Sends every .\(model.settings.tld) name to this Mac"
        }

        let count = Count.text(versions.count, "version")

        if let problem = model.problemVersion(of: kind) {
            return "\(count) · \(problem.name) cannot start"
        }

        return versions.allSatisfy(\.isRunning) ? "\(count) · all running" : count
    }
}

// A SwiftUI segmented Picker drops the colored status dots. NSSegmentedControl keeps them.
private struct VersionPicker: NSViewRepresentable {
    let versions: [ServiceVersion]
    @Binding var selection: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.trackingMode = .selectOne
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.ids = versions.map(\.id)
        control.segmentCount = versions.count

        for (index, version) in versions.enumerated() {
            control.setLabel(version.name, forSegment: index)
            control.setImage(.statusDot(version.health), forSegment: index)
            control.setImageScaling(.scaleNone, forSegment: index)
            control.setWidth(0, forSegment: index)
        }

        control.selectedSegment = versions.firstIndex { $0.id == selection } ?? 0
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    final class Coordinator: NSObject {
        var ids: [String] = []
        var selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        @objc func changed(_ control: NSSegmentedControl) {
            guard ids.indices.contains(control.selectedSegment) else {
                return
            }

            selection.wrappedValue = ids[control.selectedSegment]
        }
    }
}

private struct ServiceToolbar: ToolbarContent {
    let model: AppModel
    let service: ServiceVersion
    let restarting: Bool
    let restart: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(action: restart) {
                BusyLabel(title: "Restart", busyTitle: "Restarting…", systemImage: "arrow.clockwise", busy: restarting)
            }
            .labelStyle(.titleAndIcon)
            .disabled(!service.isActive || restarting)
        }

        ToolbarItem(placement: .primaryAction) {
            MoreMenu {
                if service.kind.isDatabase {
                    Button("Copy connection URL", systemImage: "link") {
                        copyToPasteboard(service.databaseURL()?.absoluteString ?? "")
                    }
                }

                if service.kind != .dns {
                    Button("Check for updates", systemImage: "arrow.triangle.2.circlepath") {
                        model.checkPackagesOnClick()
                    }
                    .disabled(model.checkingPackages)
                }

                if let folder = model.configFolder(of: service) {
                    Button("Show config folder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }

                if let package = model.package(of: service) {
                    Divider()

                    Button("Remove \(service.name)…", systemImage: "trash", role: .destructive) {
                        model.removal = .package(package)
                    }
                    .disabled(package.required)
                }
            }
        }
    }
}

private struct ConfigFileRow: View {
    @Environment(AppModel.self) private var model
    let service: ServiceVersion
    let file: ConfigFile

    var body: some View {
        LabeledContent("Config file") {
            HStack {
                Text(file.url.lastPathComponent)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .rowValue(.middle)

                Button(file.isYours ? "Open" : "View") {
                    model.open(file)
                }
            }
        }
        .labeledContentStyle(.rowValue)
        .help(explanation)
    }

    private var explanation: String {
        file.isYours
            ? "This file is yours. Nexus does not change it. Restart \(service.name) after a change."
            : "Nexus writes this file again after each change of a site or a setting. So your changes do not stay."
    }
}

private struct ServiceForm: View {
    @Binding var service: ServiceVersion
    let restartDone: DoneMessage?
    let dismissRestart: () -> Void

    var body: some View {
        ScrollViewReader { reader in
            Form {
                if let restartDone {
                    DoneSection(done: restartDone, dismiss: dismissRestart)
                }

                PackageCheckSection(service: service)
                StateSection(service: $service)

                switch service.kind {
                case .webservers:
                    WebserverSections(service: service)
                case .php:
                    PHPSections(service: service)
                case .mysql, .mariadb, .postgresql, .mongodb:
                    DatabaseSections(service: $service, reader: reader)
                case .redis, .mail, .dns:
                    EmptyView()
                }

                if service.kind != .dns {
                    LogSection(file: service.logFile, sampleLines: service.log)
                }
            }
            .formStyle(.grouped)
        }
    }
}

// The Mail screen shows this section too, with the SMTP port and the inbox port.
struct StateSection: View {
    @Environment(AppModel.self) private var model
    @Binding var service: ServiceVersion

    var body: some View {
        Section {
            LabeledContent("Running") {
                HStack {
                    Text(stateText)
                        .foregroundStyle(service.problem == nil ? .secondary : Color.orangeText)

                    ServiceSwitch(service: service)
                }
            }

            if !service.version.isEmpty {
                LabeledContent("Version") {
                    HStack {
                        if model.checkingPackages {
                            ProgressView()
                                .controlSize(.small)
                            Text("\(service.version) · checking for updates…")
                                .foregroundStyle(.secondary)
                        } else if let update = model.availableUpdate(of: service) {
                            Text(service.version)
                                .foregroundStyle(.secondary)
                            Button("Update to \(update)") {
                                if let package = model.package(of: service) {
                                    model.install(package)
                                }
                            }
                        } else if let problem = model.packagesProblem {
                            Text("\(service.version) · the check failed")
                                .foregroundStyle(Color.orangeText)
                                .help(problem)
                        } else if model.packagesChecked.isEmpty {
                            Text("\(service.version) · not checked yet")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(service.version) · up to date · checked \(model.packagesChecked)")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let file = model.configFile(of: service) {
                ConfigFileRow(service: service, file: file)
            }

            if service.internalPort, let port = service.ports.first {
                PortRow(title: "Port", port: port.number) {
                    model.changePort(port, of: service, to: $0)
                }
                .help("nginx sends the requests of Apache sites to this port. Only this Mac can reach it.")
            }

            if service.kind == .php {
                LabeledContent("Used by") {
                    Text(service.usedBy.isEmpty ? "No site" : service.usedBy.joined(separator: ", "))
                        .foregroundStyle(.secondary)
                        .rowValue()
                        .help(service.usedBy.joined(separator: "\n"))
                }
                .labeledContentStyle(.rowValue)
            }

            if [.mysql, .mariadb, .postgresql, .mongodb, .redis, .dns].contains(service.kind), let port = service.ports.first {
                PortRow(title: "Port", port: port.number) {
                    model.changePort(port, of: service, to: $0)
                }
            }

            if service.kind == .mongodb {
                LabeledContent("Replica set") {
                    Text("nexus · for transactions")
                        .foregroundStyle(.secondary)
                        .rowValue()
                }
                .labeledContentStyle(.rowValue)
            }

            if service.kind == .mail {
                ForEach(service.ports) { port in
                    PortRow(title: "\(port.name) port", port: port.number) {
                        model.changePort(port, of: service, to: $0)
                    }
                }
            }

            if let dataFolder = service.dataFolder {
                LabeledContent("Data folder") {
                    HStack {
                        PathText(dataFolder)
                        Button("Show in Finder") {
                            let folder = URL(filePath: (dataFolder as NSString).expandingTildeInPath)
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }
                    }
                }
                .labeledContentStyle(.rowValue)
            }
        } header: {
            Text(service.kind == .mail ? "Mail service" : service.name)
        } footer: {
            if let problem = service.problem {
                MessageText(problem.detail, title: "\(service.name) has a problem")
            } else if let note = model.securityNote(of: service) {
                Text(note)
                    .foregroundStyle(Color.orangeText)
            } else if let note = service.note {
                Text(note)
            } else if service.kind == .mail {
                Text("Each site sends its mail here. No mail leaves the Mac. mail() of PHP goes through nexus sendmail. An app with SMTP uses 127.0.0.1 and the SMTP port.")
            } else if service.kind == .redis {
                Text("redis.conf is yours. Nexus sets the port, the address 127.0.0.1, the data folder and the number of databases on the command line. These settings win over redis.conf. Restart Redis after a change.")
            }
        }
    }

    private var stateText: String {
        if let problem = service.problem {
            return problem.summary
        }

        guard service.isRunning else {
            return "stopped"
        }

        return service.since.map { "since \($0)" } ?? "running"
    }
}

private struct WebserverSections: View {
    @Environment(AppModel.self) private var model
    let service: ServiceVersion

    private var modulesFooter: String {
        let names = service.toggles.filter(\.required).map(\.name)
        let help = "Click a name to see what it does."

        guard !names.isEmpty else {
            return help
        }

        let list = EnglishList.joined(names)
        let reason = service.internalPort ? "Apache needs them behind nginx" : "nginx needs them for every site"
        return "\(list) \(names.count == 1 ? "stays" : "stay") on, because \(reason). \(help)"
    }

    var body: some View {
        if !service.internalPort {
            Section {
                ForEach(service.ports) { port in
                    PortRow(title: port.name, port: port.number) {
                        model.changePort(port, of: service, to: $0)
                    }
                }
            } header: {
                Text("Ports")
            } footer: {
                Text("Use 80 and 443 to open sites without a port in the URL. MAMP PRO and Herd also use these ports.")
            }
        }

        Section {
            ToggleGrid(service: service)
        } header: {
            Text("Modules")
        } footer: {
            Text(modulesFooter)
        }
    }
}

private struct PHPSections: View {
    @Environment(AppModel.self) private var model
    let service: ServiceVersion

    var body: some View {
        let id = service.id

        Section {
            ToggleGrid(service: service)
        } header: {
            Text("Extensions")
        } footer: {
            Text("An extension is on for every site that uses \(service.name). Click a name to see what it does.")
        }

        SQLServerDriverSection(service: service)

        CustomLinesSection(
            title: "Custom settings",
            saveTitle: "Save and restart",
            lines: Binding(
                get: { model.settingsDrafts.lines(of: id, saved: service.customSettings) },
                set: { model.settingsDrafts.edit(id, to: $0, saved: service.customSettings) }
            ),
            error: model.settingsDrafts.errors[id],
            subject: service.name,
            runs: service.isActive,
            noun: "settings",
            changed: model.settingsDrafts.drafts[id] != nil,
            saving: model.settingsDrafts.saving.contains(id),
            footer: "Nexus adds these lines after its own settings in php.ini. Nexus checks the lines before it restarts \(service.name). When a line has an error, \(service.name) keeps the old settings.",
            revert: { model.settingsDrafts.revert(id) },
            save: { model.saveCustomSettings(of: service) }
        )
    }
}

// The user installs the driver in a terminal. So the notice looks again when Nexus comes to the front.
private struct SQLServerDriverSection: View {
    let service: ServiceVersion
    @State private var isInstalled = Self.check()

    private static func check() -> Bool {
        #if DEBUG
        if DebugLaunch.hidesSQLServerDriver {
            return false
        }
        #endif

        return SQLServerDriver.isInstalled
    }

    private var missingText: String? {
        SQLServerDriver.missingText(enabled: Set(service.toggles.filter(\.enabled).map(\.name)), isInstalled: isInstalled)
    }

    var body: some View {
        Group {
            if let missingText {
                Section {
                } footer: {
                    WarningBanner(title: SQLServerDriver.missingTitle, message: missingText) {
                        Button("Copy command") {
                            copyToPasteboard(SQLServerDriver.installCommand)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isInstalled = Self.check()
        }
    }
}

private struct DatabaseSections: View {
    @Environment(AppModel.self) private var model
    @Binding var service: ServiceVersion
    let reader: ScrollViewProxy
    @State private var editedUser: String?
    @State private var editedPassword: String?

    private var databases: [DatabaseItem] {
        model.databases(of: service)
    }

    private func row(of database: DatabaseItem) -> NotificationTarget {
        .database(instance: service.id, name: database.name)
    }

    // The menu is the one of the Site screen. The design is "Service Databases Section · Restore
    // points" in nexus.pen.
    private func databaseRow(_ database: DatabaseItem) -> some View {
        let place = RestorePointPlace(target: .server(.instance(service.id), database: database.name), kind: service.kind.databaseKind)
        let work = model.work(on: place.target)

        return HStack(spacing: 10) {
            Image(systemName: "cylinder")
                .foregroundStyle(.secondary)
            MonoText(database.name)
            Spacer()
            Text(database.usedBy ?? "No site")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
                .help(database.usedBy.map { "Used by \($0)" } ?? "")
            Text(work?.shortText ?? (model.savedTargets.contains(place.target.key) ? "Saved" : database.size ?? ""))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 110, alignment: .trailing)
            OpenDatabaseButton(kind: service.kind, url: service.databaseURL(database.name))
                .disabled(work?.kind == .goingBack)
            DatabaseMenu(place: place, site: database.site)
        }
    }

    // A click on the notification of a done import shows the row of the database (owner,
    // 2026-11-14). The list loads after the screen opens. So the row can come later.
    private var markedDatabase: NotificationTarget? {
        databases.map(row(of:)).first { $0 == model.markedRow }
    }

    var body: some View {
        if let account = service.account {
            Section {
                LabeledContent("User") {
                    TextField("User", text: Binding(get: { editedUser ?? account.user }, set: { editedUser = $0 }))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 180)
                }

                LabeledContent("Password") {
                    HStack {
                        SecureField("Password", text: Binding(get: { editedPassword ?? account.password }, set: { editedPassword = $0 }), prompt: Text("No password"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(width: 180)
                        Button("Change") {
                            model.changeAccount(of: service, to: DatabaseAccount(user: editedUser ?? account.user, password: editedPassword ?? account.password))
                        }
                        .disabled(!service.isActive || (editedUser ?? account.user) == account.user && (editedPassword ?? account.password) == account.password)
                    }
                }
            } header: {
                Text("Account")
            } footer: {
                if service.kind == .mongodb, account.password.isEmpty {
                    Text("Without a password, \(service.name) needs no login. A change needs \(service.name) to run.")
                } else {
                    Text("Nexus uses this account when it imports or opens a database on \(service.name). A change needs \(service.name) to run.")
                }
            }
            // The fields keep a refused account, so the user can correct it.
            .onChange(of: account) {
                editedUser = nil
                editedPassword = nil
            }
        }

        Section {
            if let problem = model.databaseListProblems[service.id] {
                MessageText("Nexus cannot list the databases. \(problem)")
            } else if databases.isEmpty {
                Text(service.isActive ? "No databases yet." : "Start \(service.name) to see its databases.")
                    .foregroundStyle(.secondary)
            }

            ForEach(databases) { database in
                databaseRow(database)
                    .rowMark(row(of: database), marked: model.markedRow)
            }
        } header: {
            HStack {
                Text("Databases")
                Spacer()
                Button("Import database…") {
                    model.sheet = .importDatabase(instance: service.id)
                }
            }
        } footer: {
            Text("\"Import database\" copies a database from another server into \(service.name), for example from \(service.kind == .mongodb ? "Docker or Atlas" : "MAMP PRO"). The other server does not change.")
        }
        .task(id: "\(service.id) \(service.isActive)") {
            model.loadDatabases(of: service)
        }
        .task(id: markedDatabase) {
            if let markedDatabase {
                await reader.scrollAfterLayout(to: markedDatabase, anchor: .center)
            }
        }
    }
}
