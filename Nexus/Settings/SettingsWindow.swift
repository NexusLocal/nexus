import NexusCore
import NexusCrashReports
import NexusIPC
import SwiftUI
import UniformTypeIdentifiers

// Other places open a tab with its raw value, for example "mail". A stored value that is no tab,
// for example of the old Agents tab, gives General. Sharing comes after Network (owner,
// 2026-11-17).
enum SettingsTab: String {
    case general
    case sites
    case workspaces
    case databases
    case mail
    case network
    case sharing
    case certificates
    case updates
    case advanced
}

struct SettingsWindow: View {
    static let tabKey = "settingsTab"

    @Environment(AppModel.self) private var model
    @AppStorage(tabKey) private var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettings()
            }

            Tab("Sites", systemImage: "globe", value: SettingsTab.sites) {
                SitesSettings()
            }

            Tab("Workspaces", systemImage: "arrow.triangle.branch", value: SettingsTab.workspaces) {
                WorkspacesSettings()
            }

            Tab("Databases", systemImage: "cylinder.split.1x2", value: SettingsTab.databases) {
                DatabasesSettings()
            }

            Tab("Mail", systemImage: "envelope", value: SettingsTab.mail) {
                MailSettingsTab()
            }

            Tab("Network", systemImage: "network", value: SettingsTab.network) {
                NetworkSettings()
            }

            Tab("Sharing", systemImage: PublicLinkMark.systemImage, value: SettingsTab.sharing) {
                SharingSettingsTab()
            }

            Tab("Certificates", systemImage: "checkmark.shield", value: SettingsTab.certificates) {
                CertificatesSettings()
            }

            Tab("Updates", systemImage: "arrow.triangle.2.circlepath", value: SettingsTab.updates) {
                UpdatesSettings()
            }

            Tab("Advanced", systemImage: "wrench.and.screwdriver", value: SettingsTab.advanced) {
                AdvancedSettings()
            }
        }
        .frame(width: 640)
        .alert(settingsFailure?.title ?? "", isPresented: showsFailure, presenting: settingsFailure) { failure in
            FailureAlertButtons(failure: failure, place: .settings)
        } message: { failure in
            Text(ErrorDetails.split(failure.message).text)
        }
        .errorDetailsSheet(model: model, place: .settings)
        .alert("Nexus is removed", isPresented: showsUninstalled, presenting: model.uninstalled) { _ in
            Button("Quit Nexus") {
                model.moveToTrashAndQuit()
            }
        } message: { message in
            Text(message)
        }
    }

    private var showsUninstalled: Binding<Bool> {
        Binding(
            get: { model.uninstalled != nil },
            set: { shown in
                if !shown {
                    model.uninstalled = nil
                }
            }
        )
    }

    private var settingsFailure: ActionFailure? {
        model.failure.flatMap { $0.place == .settings ? $0 : nil }
    }

    private var showsFailure: Binding<Bool> {
        Binding(
            get: { settingsFailure != nil },
            set: { shown in
                if !shown {
                    model.failure = nil
                }
            }
        )
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(BackgroundServices.self) private var background
    @AppStorage(AppPreference.showInMenuBar) private var showInMenuBar = true
    @AppStorage(AppPreference.showInDock) private var showInDock = true
    @AppStorage(AppPreference.notifyServiceStops) private var notifyServiceStops = true
    @AppStorage(AppPreference.notifyImportDone) private var notifyImportDone = true
    @AppStorage(AppPreference.notifyWorkspaceReady) private var notifyWorkspaceReady = true
    @AppStorage(AppPreference.notifyOldWorkspaces) private var notifyOldWorkspaces = true
    @AppStorage(AppPreference.notifyLinkStopped) private var notifyLinkStopped = true

    private var notifiesOfSomething: Bool {
        notifyServiceStops || notifyImportDone || notifyWorkspaceReady || notifyOldWorkspaces || notifyLinkStopped
    }

    var body: some View {
        Form {
            Section {
                Toggle("Start Nexus at login", isOn: Binding(get: { background.login.isOn }, set: { background.login.setOn($0) }))
                Toggle("Show Nexus in the menu bar", isOn: $showInMenuBar)
                    .disabled(!showInDock)
                Toggle("Show Nexus in the Dock", isOn: $showInDock)
                    .disabled(!showInMenuBar)
            } header: {
                Text("Start")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("One of the two always stays on. Without the Dock icon, open Nexus from the menu bar.")

                    if background.login.needsApproval {
                        Text("Turn on Nexus in System Settings > General > Login Items & Extensions. Then Nexus starts at login.")
                            .foregroundStyle(Color.orangeText)
                    }

                    if let error = background.login.lastError {
                        Text(error)
                            .foregroundStyle(Color.orangeText)
                    }
                }
            }

            Section {
                AppPicker(title: "Terminal", systemImage: "apple.terminal", apps: model.settings.terminals, selection: model.settings.terminal) {
                    model.chooseTerminal($0)
                } add: {
                    model.addApp($0, as: .terminal)
                }

                AppPicker(title: "Code editor", systemImage: "chevron.left.forwardslash.chevron.right", apps: model.settings.editors, selection: model.settings.editor) {
                    model.chooseEditor($0)
                } add: {
                    model.addApp($0, as: .editor)
                }
            } header: {
                Text("Apps")
            } footer: {
                Text("Nexus finds the terminal apps and code editors on this Mac. \"Choose another app\" adds an app that Nexus did not find.")
            }

            Section {
                Toggle("When a service stops or fails", isOn: $notifyServiceStops)
                Toggle("When a workspace is ready", isOn: $notifyWorkspaceReady)
                Toggle("When an import is done", isOn: $notifyImportDone)
                // The old workspaces of a site (owner, 2026-11-15). Settings > Workspaces has the
                // days of this notification.
                Toggle("When workspaces are old", isOn: $notifyOldWorkspaces)
                // The end of a public link without a click of the user (group 4, 4g).
                Toggle("When a public link stops", isOn: $notifyLinkStopped)
            } header: {
                Text("Notifications")
            } footer: {
                NotificationsBlockedNote()
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .settingsTabHeight()
        .onChange(of: notifiesOfSomething) {
            if notifiesOfSomething {
                Task { await model.requestNotificationPermission() }
            }
        }
        .onAppear {
            background.refresh()

            if model.isLive {
                model.findApps()
            }
        }
    }
}

// "Choose another app…" opens a file dialog. The chosen app joins the list and becomes the
// selected app. With "None", the menus of a site have no "Open in" item for this kind of app.
private struct AppPicker: View {
    let title: String
    let systemImage: String
    let apps: [AppChoice]
    let selection: String
    let choose: (String) -> Void
    let add: (URL) -> Void
    @State private var choosesApp = false

    // Its own tag, so it also opens the file dialog when no app is selected.
    private static let chooseAnotherTag = "\u{1}choose"

    private var chosenApp: Binding<String> {
        Binding(
            get: { selection },
            set: { name in
                if name == Self.chooseAnotherTag {
                    choosesApp = true
                } else {
                    choose(name)
                }
            }
        )
    }

    var body: some View {
        Picker(title, selection: chosenApp) {
            Text("None")
                .tag("")

            Divider()

            ForEach(apps) { app in
                Label(app.name, systemImage: systemImage)
                    .tag(app.name)
            }

            Divider()

            Text("Choose another app…")
                .tag(Self.chooseAnotherTag)
        }
        .appChooser(isPresented: $choosesApp, add: add)
    }
}

private extension View {
    func appChooser(isPresented: Binding<Bool>, add: @escaping (URL) -> Void) -> some View {
        fileImporter(isPresented: isPresented, allowedContentTypes: [.applicationBundle]) { result in
            if case .success(let app) = result {
                add(app)
            }
        }
        .fileDialogDefaultDirectory(AppLocation.applications)
    }
}

private struct SitesSettings: View {
    @Environment(AppModel.self) private var model

    // nexusd keeps the defaults (D59). "newest" stands for a PHP version of nil. A default that
    // is not installed anymore gives the newest version, in nexusd too.
    private var server: Binding<String> {
        Binding(
            get: { model.siteDefaults.server.rawValue },
            set: { value in
                var defaults = model.siteDefaults
                defaults.server = WebServer(rawValue: value) ?? .nginx
                model.setSiteDefaults(defaults)
            }
        )
    }

    private var php: Binding<String> {
        Binding(
            get: { model.siteDefaults.php.flatMap { model.installedPHPVersions.contains($0) ? $0 : nil } ?? "newest" },
            set: { value in
                var defaults = model.siteDefaults
                defaults.php = value == "newest" ? nil : value
                model.setSiteDefaults(defaults)
            }
        )
    }

    // A Node line of nil comes from the files of each project (D21).
    private var node: Binding<String> {
        Binding(
            get: { model.siteDefaults.node.flatMap { model.installedNodeVersions.contains($0) ? $0 : nil } ?? NodeLines.fromProject },
            set: { value in
                var defaults = model.siteDefaults
                defaults.node = value == NodeLines.fromProject ? nil : value
                model.setSiteDefaults(defaults)
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("Webserver", selection: server) {
                    Text("nginx").tag(WebServer.nginx.rawValue)
                    Text("Apache").tag(WebServer.apache.rawValue)
                }

                Picker("PHP", selection: php) {
                    Text("Newest installed").tag("newest")
                    ForEach(model.installedPHPVersions, id: \.self) { Text("PHP \($0)").tag($0) }
                }

                Picker("Node", selection: node) {
                    Text("From the project").tag(NodeLines.fromProject)
                    ForEach(model.installedNodeVersions, id: \.self) { Text("Node \($0)").tag($0) }
                }
            } header: {
                Text("Defaults for new sites")
            } footer: {
                Text("A new Laravel site or another new site starts with these values. A change here does not change the sites that you already have.")
            }

            Section {
                Picker("Webserver", selection: wordPressServer) {
                    Text("nginx").tag(WebServer.nginx.rawValue)
                    Text("Apache").tag(WebServer.apache.rawValue)
                }

                Picker("PHP", selection: wordPressPHP) {
                    Text("Newest installed").tag("newest")
                    ForEach(wordPressPHPChoices, id: \.self) { line in
                        Text(model.installedPHPVersions.contains(line) ? "PHP \(line)" : "PHP \(line) (not installed)").tag(line)
                    }
                }
            } header: {
                Text("WordPress")
            } footer: {
                Text("A new WordPress site starts with these values. WordPress runs on nginx and on Apache. Only Apache reads the rules that plugins write into .htaccess. Many plugins are not tested on PHP 8.5 yet.")
            }

            Section {
                Picker("Stop a dev server after", selection: devServerStop) {
                    ForEach(DevServerStop.allCases, id: \.self) { stop in
                        Text(stop.title).tag(stop)
                    }
                }
            } header: {
                Text("Dev servers")
            } footer: {
                Text("A dev server runs while you work on a site: Vite (npm run dev) for a Laravel site, or the app itself for a Node.js site such as Next.js or Nuxt. Nexus starts it when you open a page of the site or a workspace. That page waits a few seconds. When no page loads for this time and no tab with the site is open, Nexus stops it. So it uses no memory while you do not work on the site. With Never, Nexus does not stop it after its start.")
            }
        }
        .formStyle(.grouped)
        .settingsTabHeight()
    }

    // One setting for each dev server and each Node.js app at once (owner, 2026-11-15).
    private var devServerStop: Binding<DevServerStop> {
        Binding(
            get: { model.devServerStop },
            set: { model.setDevServerStop($0) }
        )
    }

    // A new WordPress site gets its own webserver and PHP version (owner, 2026-11-06). A PHP version
    // that is not installed stays in the list. nexusd then gives the PHP version of a new site.
    private var wordPressServer: Binding<String> {
        Binding(
            get: { model.siteDefaults.forWordPress.server.rawValue },
            set: { value in
                var defaults = model.siteDefaults
                defaults.wordPress = WordPressDefaults(server: WebServer(rawValue: value) ?? .apache, php: defaults.forWordPress.php)
                model.setSiteDefaults(defaults)
            }
        )
    }

    private var wordPressPHP: Binding<String> {
        Binding(
            get: { model.siteDefaults.forWordPress.php ?? "newest" },
            set: { value in
                var defaults = model.siteDefaults
                defaults.wordPress = WordPressDefaults(server: defaults.forWordPress.server, php: value == "newest" ? nil : value)
                model.setSiteDefaults(defaults)
            }
        )
    }

    private var wordPressPHPChoices: [String] {
        let chosen = model.siteDefaults.forWordPress.php.map { [$0] } ?? []
        return Array(Set(model.installedPHPVersions + chosen)).sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }
}

private struct WorkspacesSettings: View {
    private static let dayChoices = [1, 3, 7, 14, 30]

    @Environment(AppModel.self) private var model
    @AppStorage(AppPreference.notifyOldWorkspaces) private var notifyOldWorkspaces = true
    @State private var settings = WorkspaceSettings()
    @State private var dumps: [DatabaseDump] = []
    @State private var confirmsEmptyTrash = false
    @State private var mergedConfirmation: MergedConfirmation?

    // A choice of "Remove" that waits for a yes, with the workspaces that go at once.
    private struct MergedConfirmation {
        let choice: MergedWorkspaceRemoval
        let list: MergedWorkspaceList
    }

    // A new choice of "Remove" can remove workspaces at once. So nexusd first says which workspaces
    // go with that choice. The user then confirms them (owner, 2026-12-18, issue #23). The picker
    // keeps the old choice until then. Without such workspaces the choice needs no question.
    private var removeMerged: Binding<MergedWorkspaceRemoval> {
        Binding(
            get: { settings.removeMergedAfter },
            set: { choice in
                guard model.isLive, choice != .never, choice != settings.removeMergedAfter else {
                    setting(\.removeMergedAfter).wrappedValue = choice
                    return
                }

                Task {
                    guard case .mergedWorkspaces(let list) = await model.perform(.mergedWorkspaces(after: choice), failure: "Nexus cannot check the merged workspaces", place: .settings) else {
                        return
                    }

                    if list.going.isEmpty {
                        setting(\.removeMergedAfter).wrappedValue = choice
                    } else {
                        mergedConfirmation = MergedConfirmation(choice: choice, list: list)
                    }
                }
            }
        )
    }

    private var trashSummary: String {
        let size = ByteCountFormatter.string(fromByteCount: dumps.reduce(0) { $0 + $1.bytes }, countStyle: .file)

        return "\(Count.text(dumps.count, "dump")) · \(size)"
    }

    // The state of nexusd can hold a value that is not a choice. The picker shows that value too.
    private static func choices(_ choices: [Int], with current: Int) -> [Int] {
        Array(Set(choices + [current])).sorted()
    }

    private func setting<Value>(_ path: WritableKeyPath<WorkspaceSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: path] },
            set: { value in
                settings[keyPath: path] = value
                model.send(.setWorkspaceSettings(settings), failure: "The settings of the workspaces did not change", place: .settings) { _ in
                    Task { await load() }
                }
            }
        )
    }

    private func chooseWorktreeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the folder for new worktrees."

        guard panel.runModal() == .OK, let chosen = panel.url else {
            return
        }

        setting(\.worktreeFolder).wrappedValue = chosen.path(percentEncoded: false)
    }

    private func load() async {
        if case .workspaceSettings(let current) = await model.perform(.workspaceSettings, failure: "Nexus cannot read the settings of the workspaces", place: .settings) {
            settings = current
        }

        if case .dumps(let current) = await model.perform(.dumps, failure: "Nexus cannot read the trash", place: .settings) {
            dumps = current
        }
    }

    var body: some View {
        Form {
            // The design is the section "Idle workspaces" of "Settings Workspaces" in nexus.pen
            // (owner, 2026-11-15).
            Section {
                Picker("Stop after", selection: setting(\.stopIdleAfter)) {
                    ForEach(WorkspaceIdleTime.allCases, id: \.self) { time in
                        Text(time.title).tag(time)
                    }
                }
            } header: {
                Text("Idle workspaces")
            } footer: {
                Text("Nexus stops the database servers and the background processes of a workspace without activity. \(WorkspaceIdleText.startsAgain) Activity is a page, a command through Nexus or a git change. The menu of a workspace row turns this off for one workspace.")
            }

            // Old workspaces (owner, 2026-11-15). The design is the section "Old workspaces" of
            // "Settings Workspaces" in nexus.pen. The switch of the notification is in Settings >
            // General.
            Section {
                Picker("Old after", selection: setting(\.oldAfterDays)) {
                    ForEach(Self.choices(OldWorkspaces.dayChoices, with: settings.oldAfterDays), id: \.self) { days in
                        Text(Count.text(days, "day")).tag(days)
                    }
                }

                Picker("Notify again", selection: setting(\.notifyOldEvery)) {
                    ForEach(Self.choices(OldWorkspaces.reminderChoices, with: settings.notifyOldEvery), id: \.self) { days in
                        Text(OldWorkspaces.reminderText(days: days)).tag(days)
                    }
                }
                .disabled(!notifyOldWorkspaces)
            } header: {
                Text("Old workspaces")
            } footer: {
                Text("The button Review… on the Site screen shows the old workspaces of a site. A notification names them until they get activity or you remove them. Settings > General turns this notification on or off.")
            }

            // Merged workspaces (owner, 2026-12-18, issue #23). The design is the section "Merged
            // workspaces" of "Settings Workspaces" in nexus.pen.
            Section {
                Picker(MergedWorkspaces.rowTitle, selection: removeMerged) {
                    ForEach(MergedWorkspaceRemoval.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
            } header: {
                Text(MergedWorkspaces.sectionTitle)
            } footer: {
                Text(MergedWorkspaces.footer)
            }

            // The design is the section "Removed workspaces" of "Settings Workspaces" in nexus.pen
            // (owner, 2026-11-16).
            Section {
                Toggle("Write a dump of each database first", isOn: setting(\.dumpsBeforeRemoval))

                Picker("Keep database dumps for", selection: setting(\.dumpDays)) {
                    ForEach(Self.choices(Self.dayChoices, with: settings.dumpDays), id: \.self) { days in
                        Text(Count.text(days, "day")).tag(days)
                    }
                }

                LabeledContent("Trash") {
                    HStack {
                        Text(trashSummary)
                            .foregroundStyle(.secondary)
                            .rowValue()

                        Button("Show in Finder") {
                            NSWorkspace.shared.open(NexusPaths.standard.trash)
                        }

                        Button("Empty Trash…") {
                            confirmsEmptyTrash = true
                        }
                        .disabled(dumps.isEmpty)
                    }
                }
                .labeledContentStyle(.rowValue)
            } header: {
                Text("Removed workspaces")
            } footer: {
                Text("When git no longer lists a worktree, Nexus removes its workspace. With the switch on, Nexus writes a dump of each database to the trash first. Without the dumps a removal is faster, but Nexus cannot give the data back.")
            }

            Section {
                Picker("Place", selection: setting(\.worktreePlace)) {
                    ForEach(WorktreePlace.allCases, id: \.self) { place in
                        Text(place.displayName).tag(place)
                    }
                }

                if settings.worktreePlace == .folder {
                    LabeledContent("Folder") {
                        HStack {
                            Text(settings.worktreeFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "None")
                                .foregroundStyle(.secondary)
                                .rowValue(.middle)

                            Button("Choose…") {
                                chooseWorktreeFolder()
                            }
                        }
                    }
                    .labeledContentStyle(.rowValue)
                }
            } header: {
                Text("New worktrees")
            } footer: {
                Text("\"New workspace\" and nexus workspace create <branch> make the git worktree here. In the project, Nexus adds only /\(NewWorktree.projectFolder)/ to .git/info/exclude, so git status does not show it. That file stays on this Mac. Next to the project, a worktree of shop for the branch fix gets the folder shop-fix. In a folder of your choice, it gets <folder>/shop/fix.")
            }

            Section {
                Picker("Databases", selection: setting(\.newWorkspaceDatabases)) {
                    ForEach(WorkspaceDatabaseKind.defaultChoices, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }

                Toggle("Run composer install when composer.lock is different", isOn: setting(\.runsComposerInstall))
                    .toggleStyle(.switch)

                Toggle("Run npm ci, yarn install or pnpm install when the lock file is different", isOn: setting(\.runsNpmInstall))
                    .toggleStyle(.switch)
            } header: {
                Text("New workspaces")
            } footer: {
                Text("With \"Empty database\", Nexus makes each database of the site again without tables, on the server of the workspace. Then the commands of the site make the tables, for example php artisan migrate. Each site can choose for itself on its own screen. A WordPress site always gets a copy, because WordPress has no migrations.\nNexus clones vendor and node_modules from the main checkout. A clone uses no extra disk until a file changes.")
            }
        }
        .formStyle(.grouped)
        .settingsTabHeight()
        .task {
            await load()
        }
        .alert("Remove all dumps from the trash?", isPresented: $confirmsEmptyTrash) {
            Button("Empty Trash", role: .destructive) {
                model.send(.emptyTrash, failure: "Nexus did not empty the trash", place: .settings) { _ in
                    Task { await load() }
                }
            }

            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You cannot restore these databases after this.")
        }
        // The design is "Alert Remove Merged Workspaces" in nexus.pen.
        .alert(
            MergedWorkspaces.confirmationTitle(count: mergedConfirmation?.list.going.count ?? 0),
            isPresented: Binding(get: { mergedConfirmation != nil }, set: { if !$0 { mergedConfirmation = nil } }),
            presenting: mergedConfirmation
        ) { confirmation in
            Button(OldWorkspaces.confirmationButton(count: confirmation.list.going.count), role: .destructive) {
                setting(\.removeMergedAfter).wrappedValue = confirmation.choice
            }

            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(MergedWorkspaces.confirmationMessage(
                choice: confirmation.choice,
                sites: confirmation.list.goingBySite,
                dumpDays: confirmation.list.dumpDays,
                hasDatabases: confirmation.list.going.contains(where: \.hasDatabases)
            ))
        }
    }
}

private struct DatabasesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var editedUser: String?
    @State private var editedPassword: String?
    @State private var addsApp = false

    private var account: DatabaseAccount {
        model.settings.newInstanceAccount
    }

    private var isChanged: Bool {
        (editedUser ?? account.user) != account.user || (editedPassword ?? account.password) != account.password
    }

    var body: some View {
        Form {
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
                            model.setNewInstanceAccount(DatabaseAccount(user: editedUser ?? account.user, password: editedPassword ?? account.password))
                        }
                        .disabled(!isChanged)
                    }
                }
            } header: {
                Text("New instances")
            } footer: {
                Text("A new MySQL, MariaDB, PostgreSQL or MongoDB instance gets this account. Change the account of an instance on its own screen.")
            }

            Section {
                ForEach(model.settings.databaseApps) { app in
                    LabeledContent {
                        HStack {
                            Text(app.opens)
                                .foregroundStyle(.secondary)
                                .rowValue()

                            RowRemoveButton(help: "Remove \(app.name)") {
                                model.removeDatabaseApp(app)
                            }
                        }
                    } label: {
                        Label(app.name, systemImage: "cylinder.split.1x2")
                    }
                    .labeledContentStyle(.rowValue)
                }

                Button("Add app…") {
                    addsApp = true
                }
                .trailingInRow()
                .appChooser(isPresented: $addsApp) {
                    model.addApp($0, as: .database)
                }
            } header: {
                Text("Database apps")
            } footer: {
                Text("Nexus finds the database apps on this Mac. \"Add app…\" adds an app that Nexus did not find, or an app that you removed.")
            }

            Section {
                DatabaseAppPicker(title: "MySQL and MariaDB", kind: .mysql, selection: model.settings.mysqlApp)
                DatabaseAppPicker(title: "PostgreSQL", kind: .postgresql, selection: model.settings.postgresqlApp)
                DatabaseAppPicker(title: "MongoDB", kind: .mongodb, selection: model.settings.mongodbApp)
            } header: {
                Text("Open with")
            } footer: {
                Text("\"Open\" uses this app. The arrow next to \"Open\" shows the other apps. With \"None\", a database shows \"Copy URL\" instead of \"Open\".")
            }

            RestorePointSettingsSection()
        }
        .formStyle(.grouped)
        .settingsTabHeight()
        // The fields keep a refused account, so the user can correct it.
        .onChange(of: account) {
            editedUser = nil
            editedPassword = nil
        }
        .onAppear {
            if model.isLive {
                model.findApps()
            }
        }
    }
}

// The design is the section "Restore points" of "Settings Databases" in nexus.pen, and "Settings
// Databases · Restore points" for the two texts that do not always show.
private struct RestorePointSettingsSection: View {
    private static let dayChoices = [1, 3, 7, 14, 30]

    @Environment(AppModel.self) private var model

    private var settings: RestorePointSettings {
        model.restorePointSettings
    }

    private var summary: String {
        let list = RestorePointList(points: model.restorePoints)
        return "\(Count.text(list.points.count, "restore point")) · \(list.bytes.formatted(.byteCount(style: .file)))"
    }

    private func setting<Value>(_ path: WritableKeyPath<RestorePointSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: path] },
            set: { value in
                var changed = settings
                changed[keyPath: path] = value
                model.setRestorePointSettings(changed)
            }
        )
    }

    var body: some View {
        Section {
            Toggle("Save before a command that empties a database", isOn: setting(\.beforeEmptying))
            Toggle("Save before each php artisan migrate", isOn: setting(\.beforeMigrating))
            Toggle("Save every day", isOn: setting(\.everyDay))

            Picker("Keep the restore points of Nexus for", selection: setting(\.days)) {
                ForEach(Set(Self.dayChoices + [settings.days]).sorted(), id: \.self) { days in
                    Text(Count.text(days, "day")).tag(days)
                }
            }

            LabeledContent("All restore points") {
                HStack {
                    Text(summary)
                        .foregroundStyle(.secondary)
                        .rowValue()

                    Button("Show in Finder") {
                        NSWorkspace.shared.open(NexusPaths.standard.restorePoints)
                    }
                    .disabled(model.restorePoints.isEmpty)
                }
            }
            .labeledContentStyle(.rowValue)
        } header: {
            Text("Restore points")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if model.pathSetting == .off, settings.beforeEmptying || settings.beforeMigrating {
                    pathWarning
                }

                if settings.everyDay {
                    Text("Once a day, Nexus saves the development database of each site that runs, but only when it changed. It does not save the databases of workspaces.")
                }

                Text("Commands such as php artisan migrate:fresh and wp db reset empty a database. Nexus saves first when \"Add Nexus to PATH\" is on, or when the command starts with nexus. It never does this for a test database or in a workspace. A restore point that you save yourself stays until you remove it.")
            }
        }
        .toggleStyle(.switch)
        .task {
            model.readPathSetting()
            await model.loadRestorePointSettings()
        }
    }

    private var pathWarning: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.statusOrange)

            Text("Your terminal does not use the PHP of Nexus. So Nexus only saves first when a command starts with nexus, for example nexus php artisan migrate:fresh.")
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)

            Button("Add Nexus to PATH") {
                model.setAddToPath(true)
            }
            .fixedSize()
        }
        .padding(10)
        .background(Color.warningBackground, in: .rect(cornerRadius: 8))
    }
}

// "None" is also the choice when Nexus finds no app for this kind of database.
private struct DatabaseAppPicker: View {
    @Environment(AppModel.self) private var model
    let title: String
    let kind: ServiceKind
    let selection: String

    var body: some View {
        Picker(title, selection: Binding(get: { selection }, set: { model.chooseDatabaseApp($0, for: kind) })) {
            Text("None")
                .tag("")

            Divider()

            ForEach(model.databaseApps(for: kind)) { app in
                Text(app.name)
                    .tag(app.name)
            }
        }
    }
}

// One row of the port list. The names of the ports repeat, for example "Port" of each database.
// So the id names the service too. With the name alone, every database row showed the first
// database.
private struct PortLine: Identifiable {
    let service: ServiceVersion
    let port: ServicePort

    var id: String {
        "\(service.id) \(port.name)"
    }
}

private struct PortGroup: Identifiable {
    let title: String
    let lines: [PortLine]
    var footer: [String] = []

    var id: String {
        title
    }
}

private struct NetworkSettings: View {
    @Environment(AppModel.self) private var model
    @State private var newTLD: String?

    private var tld: Binding<String> {
        Binding(
            get: { model.changingTLD ?? model.settings.tld },
            set: { value in
                if value != model.settings.tld {
                    newTLD = value
                }
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("Domain for sites", selection: tld) {
                    ForEach(HostName.devTLDsInOrder, id: \.self) { Text(".\($0)").tag($0) }
                }
                .disabled(model.changingTLD != nil)

                Toggle("Allow other devices on the network", isOn: Binding(get: { model.isLANAccessOn }, set: { model.setLANAccess($0) }))
                    .toggleStyle(.switch)
            } header: {
                Text("Domains")
            } footer: {
                Text(HostName.usesHostsFile(model.settings.tld)
                    ? HostName.hostsFileNote(model.settings.tld)
                    : "Only \(HostName.devTLDList(conjunction: "and")) are possible. Other endings can send real traffic of this Mac to Nexus.")
            }

            ForEach(portGroups()) { group in
                Section {
                    ForEach(group.lines) { row in
                        PortRow(title: portTitle(service: row.service, port: row.port), port: row.port.number) {
                            model.changePort(row.port, of: row.service, to: $0, place: .settings)
                        }
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    if !group.footer.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(group.footer, id: \.self) { line in
                                Text(line)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .settingsTabHeight()
        .alert("Change the domain to .\(newTLD ?? "")?", isPresented: Binding(get: { newTLD != nil }, set: { if !$0 { newTLD = nil } }), presenting: newTLD) { tld in
            Button("Change") {
                model.changeTLD(to: tld)
            }
            Button("Cancel", role: .cancel) {}
        } message: { tld in
            Text(model.tldChangeMessage(to: tld))
        }
    }

    // The ports of one kind of service sit together, from the lowest number to the highest. So a
    // free number and a port that is used twice are easy to see.
    // The last group that has ports gets the text about all ports.
    private func portGroups() -> [PortGroup] {
        let lines = model.services
            .flatMap { service in service.ports.map { PortLine(service: service, port: $0) } }
            .sorted { $0.port.number < $1.port.number }

        var groups = [
            PortGroup(title: "Webserver ports", lines: lines.filter { $0.service.kind == .webservers }, footer: ["Apache gets the requests of its sites from nginx. So it needs no HTTPS port."]),
            PortGroup(title: "Database ports", lines: lines.filter { $0.service.kind.isDatabase }),
            PortGroup(title: "Mail ports", lines: lines.filter { $0.service.kind == .mail }),
            PortGroup(title: "Other ports", lines: lines.filter { ![.webservers, .mail].contains($0.service.kind) && !$0.service.kind.isDatabase }),
        ].filter { !$0.lines.isEmpty }

        if !groups.isEmpty {
            groups[groups.count - 1].footer.append("Every service has its own port. When a port is in use, Nexus shows the program that uses it.")
        }

        return groups
    }

    private func portTitle(service: ServiceVersion, port: ServicePort) -> String {
        if service.internalPort {
            return "\(service.name) (internal)"
        }

        return service.ports.count > 1 ? "\(service.name.split(separator: " ").first ?? "") \(port.name)" : service.name
    }
}

private struct CertificatesSettings: View {
    @Environment(AppModel.self) private var model

    private var certificateFile: String? {
        model.rootCertificate.flatMap { model.existingPath($0.file) }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("\(NexusVariant.current.name) Root CA") {
                    if let info = model.rootCertificate, info.trusted {
                        Label("Trusted · valid until \(info.validUntil?.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) ?? "")", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Trust…") {
                            Task { await model.trustRootCertificate() }
                        }
                    }
                }

                LabeledContent("Certificate file") {
                    Button("Show in Finder") {
                        if let certificateFile {
                            model.showInFinder(certificateFile)
                        }
                    }
                    .disabled(certificateFile == nil)
                }

                LabeledContent("Keychain") {
                    Button("Open Keychain Access") {
                        model.openKeychainAccess()
                    }
                }
            } header: {
                Text("Root certificate")
            } footer: {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Nexus signs a certificate for each site with this root certificate. Its private key stays in your login keychain. macOS asks for your password when you trust it.")
                    InfoBanner(text: "Firefox uses its own certificate list. In Firefox, open Settings > Privacy & Security > View Certificates > Authorities > Import, and choose the certificate file.")
                        .foregroundStyle(.primary)
                }
            }
        }
        .formStyle(.grouped)
        .settingsTabHeight()
        .task {
            await model.loadRootCertificate()
        }
    }
}

private struct UpdatesSettings: View {
    @Environment(AppUpdater.self) private var updater

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        @Bindable var updater = updater

        Form {
            Section {
                Toggle("Check for updates automatically", isOn: $updater.checksAutomatically)
                Toggle("Install updates automatically", isOn: $updater.installsAutomatically)
                    .disabled(!updater.checksAutomatically)
                LabeledContent("Last check") {
                    HStack {
                        Text(updater.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
                            .rowValue()

                        Button("Check now") {
                            updater.check()
                        }
                        .disabled(!updater.canCheck)
                    }
                }
                .labeledContentStyle(.rowValue)
            } header: {
                Text(verbatim: NexusVariant.current.name)
            } footer: {
                Text(verbatim: "Nexus checks for updates every hour. With automatic install, Nexus downloads an update by itself and then asks you to restart. \(NexusVariant.current.name) \(version) comes from \(AppUpdater.repository). The updates of the packages are on the Packages screen.")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .settingsTabHeight()
    }
}

private struct AdvancedSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(BackgroundServices.self) private var background
    @State private var confirmsUninstall = false
    @AppStorage(CrashReports.setting) private var sendsCrashReports = true

    private let paths = NexusPaths.standard

    var body: some View {
        Form {
            Section("Folders") {
                folderRow("Data", folder: paths.root)
                folderRow("Logs", folder: paths.logs)
            }

            Section {
                LabeledContent("nexusd") {
                    RegistrationState(registration: background.daemon, enabled: "Running")
                }

                LabeledContent("Helper") {
                    HStack {
                        RegistrationState(registration: background.helper, enabled: "Allowed")
                        Button("Open Login Items") {
                            background.helper.openLoginItemsSettings()
                        }
                    }
                }
            } header: {
                Text("Background items")
            } footer: {
                let resolver = HostName.usesHostsFile(model.settings.tld) ? "" : "/etc/resolver/\(model.settings.tld) and "
                Text("nexusd runs the services. The helper writes \(resolver)the lines in /etc/hosts.")
            }

            Section {
                Toggle("Send crash reports to Nexus", isOn: $sendsCrashReports)
                    .toggleStyle(.switch)
            } header: {
                Text("Crash reports")
            } footer: {
                Text("Crash reports are anonymous. A report holds the place of the crash in the code and the versions of Nexus and macOS. It holds no IP address, no location, no names of your sites and no name of your home folder. The reports help us to improve Nexus.")
            }

            Section {
                LabeledContent("Remove Nexus from this Mac") {
                    Button("Uninstall…") {
                        confirmsUninstall = true
                    }
                }
            } header: {
                Text("Uninstall")
            } footer: {
                Text("Stops all services and removes the helper, the resolver file, the lines in /etc/hosts and the root CA. Nexus then moves to the Trash. Your sites, data folder and databases stay on disk.")
            }
        }
        .formStyle(.grouped)
        .settingsTabHeight()
        .onAppear {
            background.refresh()
        }
        .onChange(of: sendsCrashReports) {
            CrashReports.apply(process: "app", isOn: sendsCrashReports)
            model.send(.crashReports(enabled: sendsCrashReports), failure: "nexusd did not change its crash reports", place: .settings)
        }
        .alert("Remove Nexus from this Mac?", isPresented: $confirmsUninstall) {
            Button("Uninstall", role: .destructive) {
                model.uninstall()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nexus stops all services. It removes the helper, the resolver file, the lines in /etc/hosts and the root CA. Nexus then moves to the Trash. Your sites, the data folder and the databases stay on disk.")
        }
    }

    private func folderRow(_ title: String, folder: URL) -> some View {
        let path = ((folder.path(percentEncoded: false) as NSString).standardizingPath as NSString).abbreviatingWithTildeInPath

        return LabeledContent(title) {
            HStack {
                PathText(path)
                Button("Show in Finder") {
                    model.showInFinder(path)
                }
            }
        }
        .labeledContentStyle(.rowValue)
    }
}

// A tab is as tall as its content, up to the height of the Workspaces tab (610 on 2026-11-13). A
// longer tab scrolls inside that height. An example is Network with many ports. A small screen
// gets a lower limit. The title bar and the tab bar need about 100 points of the screen.
private struct SettingsTabLayout: Layout {
    static let maximumHeight: CGFloat = 610
    static let windowBars: CGFloat = 100

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else {
            return .zero
        }

        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let screenLimit = (NSScreen.main?.visibleFrame.height).map { height in height - Self.windowBars } ?? Self.maximumHeight

        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, Self.maximumHeight, screenLimit))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension View {
    func settingsTabHeight() -> some View {
        SettingsTabLayout {
            self
        }
    }
}

private struct RegistrationState: View {
    let registration: BackgroundServiceRegistration
    let enabled: String

    var body: some View {
        if registration.isEnabled {
            Label(enabled, systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Text(registration.summary)
                .foregroundStyle(Color.orangeText)
        }
    }
}
