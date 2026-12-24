import AppKit
import NexusCore
import NexusIPC
import SwiftUI

struct MainWindow: View {
    static let id = "main"

    // The task below runs again each time the window opens. The launch arguments apply one time.
    private static var launchArgumentsApplied = false

    @Environment(AppModel.self) private var model
    @Environment(BackgroundServices.self) private var background
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var groupName = ""

    var body: some View {
        @Bindable var model = model

        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 320)
        } detail: {
            detail
        }
        .frame(minWidth: 900, minHeight: 600)
        .task {
            // The view goes when the window closes. So the click keeps the action and not the
            // view.
            let openMainWindow = openWindow
            NotificationClicks.shared.connect(openMainWindow: { openMainWindow(id: MainWindow.id) })

            // A new user first reads why in the first run, and clicks Allow there.
            if AppPreference.isOn(AppPreference.firstRunDone) {
                background.registerIfNeeded()
            } else {
                background.refresh()
            }

            guard !Self.launchArgumentsApplied else {
                return
            }

            Self.launchArgumentsApplied = true

            #if DEBUG
            DebugLaunch.apply(to: model) { openSettings() }
            #endif

            await openFirstRunIfNeeded()
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .newSite:
                NewSiteSheet()
            case .importSite(let backup):
                NewSiteSheet(importing: true, backup: backup)
            case .addSite(let folder, let manyProjects):
                AddSiteSheet(folder: folder, manyProjects: manyProjects, tld: model.settings.tld)
            case .editAliases(let host):
                if let site = model.site(host) {
                    EditAliasesSheet(site: site)
                } else {
                    Color.clear
                        .onAppear { model.sheet = nil }
                }
            case .importDatabase(let instance, let source, let dumpInto):
                ImportDatabaseSheet(instance: instance, source: source, dumpInto: dumpInto)
            case .portInUse(let id, let holder):
                if let service = model.service(id) {
                    PortInUseSheet(service: service, holder: holder)
                } else {
                    Color.clear
                        .onAppear { model.sheet = nil }
                }
            case .oldWorkspaces(let host):
                OldWorkspacesSheet(host: host)
            case .share(let host):
                ShareSheet(host: host)
            case .moveFromHerd:
                HerdMoveSheet()
            case .restorePoints(let scope):
                RestorePointsSheet(scope: scope)
            }
        }
        .finishedExportAlert(model)
        .alert(model.windowFailure?.title ?? "", isPresented: showsFailure, presenting: model.windowFailure) { failure in
            FailureAlertButtons(failure: failure, place: .window)
        } message: { failure in
            Text(ErrorDetails.split(failure.message).text)
        }
        .errorDetailsSheet(model: model, place: .window)
        .agentAlert(model.agents)
        .alert(groupNamingTitle, isPresented: showsGroupNaming, presenting: model.groupNaming) { naming in
            TextField("Name", text: $groupName)
            Button(namingButton(naming)) {
                name(naming)
            }
            .disabled(!isValidGroupName(for: naming))
            Button("Cancel", role: .cancel) {}
        }
        .alert(removalTitle, isPresented: showsRemoval, presenting: model.removal) { removal in
            Button("Remove", role: .destructive) {
                model.confirm(removal)
            }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            switch removal {
            case .site(let site):
                if let parkedFolder = site.parkedFolder {
                    Text("Nexus removes the settings of \(site.host). The folder of projects \(parkedFolder) then makes a site of this project again, with the settings of that folder.")
                } else {
                    Text("The folder and its files stay. Nexus removes only the site.")
                }
            case .parkedFolder(let folder):
                Text(parkedFolderRemoval(folder))
            case .package(let package):
                Text(packageRemoval(package))
            case .workspace(let workspace, let site, let days):
                Text(workspaceRemoval(workspace, of: site, dumpDays: days))
            }
        }
        .onChange(of: model.groupNaming?.id) {
            if case .rename(let name) = model.groupNaming {
                groupName = name
            } else {
                groupName = ""
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            background.refresh()
        }
    }

    // A Mac that has the required packages, the helper and a trusted root CA needs no first run.
    // That is an install from before the first run, or one whose app settings were removed.
    private func openFirstRunIfNeeded() async {
        if CommandLine.arguments.contains("--first-run") {
            openWindow(id: FirstRunWindow.id)
            return
        }

        guard !AppPreference.isOn(AppPreference.firstRunDone), model.isLive else {
            return
        }

        #if DEBUG
        guard !DebugLaunch.checksTheLook else {
            return
        }
        #endif

        guard await model.isSetUp(helperAllowed: background.helper.isEnabled) else {
            openWindow(id: FirstRunWindow.id)
            return
        }

        UserDefaults.standard.set(true, forKey: AppPreference.firstRunDone)
    }

    private var groupNamingTitle: String {
        if case .rename(let name) = model.groupNaming {
            return "Rename \(name)"
        }

        return "New group"
    }

    private var showsGroupNaming: Binding<Bool> {
        Binding(
            get: { model.groupNaming != nil },
            set: { shown in
                if !shown {
                    model.groupNaming = nil
                }
            }
        )
    }

    private func namingButton(_ naming: GroupNaming) -> String {
        if case .rename = naming {
            return "Rename"
        }

        return "Create"
    }

    // A rename to the same name with other capitals is a valid change.
    private func isValidGroupName(for naming: GroupNaming) -> Bool {
        let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)

        if case .rename(let old) = naming, old.lowercased() == name.lowercased() {
            return old != name
        }

        return !name.isEmpty && !model.hasGroup(named: name)
    }

    private func name(_ naming: GroupNaming) {
        switch naming {
        case .new(let host):
            model.createGroup(groupName, moving: host)
        case .rename(let old):
            model.renameGroup(old, to: groupName)
        }
    }

    private var removalTitle: String {
        switch model.removal {
        case .site(let site): "Remove \(site.host)?"
        case .parkedFolder(let folder): "Remove the folder of projects \(folder.name)?"
        case .package(let package): "Remove \(package.name)?"
        case .workspace(let workspace, _, _): "Remove the workspace \(workspace.name)?"
        case nil: ""
        }
    }

    // nexusd keeps the data folder of a database. It refuses a removal while a service or a
    // site uses the package, and says why.
    private func packageRemoval(_ package: PackageItem) -> String {
        if ServiceKind(package: package.package)?.isDatabase == true {
            return "Nexus removes the program files of \(package.name). Its databases stay in its data folder. An install later uses them again."
        }

        return "Nexus removes the program files of \(package.name). You can install it again later."
    }

    // A project with settings of its own is an added site for nexusd. It stays when its folder of
    // projects goes.
    private func parkedFolderRemoval(_ folder: ParkedFolder) -> String {
        let message = "Its projects are not sites anymore. The folders and their files stay."
        let kept = model.allSites.filter { $0.parkedFolder == folder.path && $0.hasOwnSettings }.map(\.host)

        guard !kept.isEmpty else {
            return message
        }

        let names = EnglishList.joined(kept)
        let settings = kept.count == 1 ? "has settings of its own, so it stays a site" : "have settings of their own, so they stay sites"
        return "\(message) \(names) \(settings)."
    }

    // The design is "Alert Remove Workspace" in nexus.pen (owner, 2026-11-15). git deletes the whole
    // folder, also the files that git ignores. The branch keeps the commits. The other sites of the
    // project lose the workspace too. A name on two servers gives two dumps with one name.
    private func workspaceRemoval(_ workspace: WorkspaceInfo, of site: SiteItem, dumpDays: Int?) -> String {
        let folder = (workspace.worktree as NSString).abbreviatingWithTildeInPath
        let databases = Array(Set((workspace.databases ?? []).map(\.name))).sorted()
        let dumps = databases.map { Workspace.databaseName($0, workspace: workspace.name) }.sorted()
        let preparing = workspace.state == nil || workspace.state == .preparing
        let others = model.allSites.filter { other in other.host != site.host && other.workspaces.contains { $0.worktree == workspace.worktree } }.map(\.host)
        var sentences = ["git removes the folder \(folder) with all its files."]

        if let branch = workspace.branch {
            sentences.append("The branch \(branch) stays.")
        }

        if !databases.isEmpty {
            sentences.append(OldWorkspaces.dumpSentence(of: EnglishList.joined(dumpDays == nil ? databases : dumps), dumpDays: dumpDays))
        } else if !preparing {
            sentences.append("This workspace has no databases. So the trash gets no dump.")
        }

        if preparing {
            sentences.append(dumpDays == nil ? "The setup of the workspace stops." : "The setup of the workspace stops. A database copy that did not end gets no dump.")
        }

        if !others.isEmpty {
            let (verb, owner) = others.count == 1 ? ("uses", "Its") : ("use", "Their")
            sentences.append("\(EnglishList.joined(others)) \(verb) the same project. \(owner) workspace \(workspace.name) goes too.")
        }

        return sentences.joined(separator: " ")
    }

    private var showsRemoval: Binding<Bool> {
        Binding(
            get: { model.removal != nil },
            set: { shown in
                if !shown {
                    model.removal = nil
                }
            }
        )
    }

    private var showsFailure: Binding<Bool> {
        Binding(
            get: { model.windowFailure != nil },
            set: { shown in
                if !shown {
                    model.failure = nil
                }
            }
        )
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .site(let host):
            if let site = model.site(host) {
                SiteScreen(site: site)
                    .id(host)
            } else {
                OverviewScreen()
            }
        case .service(.mail):
            MailScreen()
        case .service(let kind):
            ServiceScreen(kind: kind)
                .id(kind)
        case .agents:
            AgentsScreen()
        case .commandLine:
            CommandLineScreen()
        case .dumps:
            DumpsScreen()
        case .logs:
            LogsScreen()
        case .packages:
            PackagesScreen()
        case .overview, nil:
            OverviewScreen()
        }
    }
}

#Preview {
    MainWindow()
        .environment(AppModel.sample())
        .environment(BackgroundServices())
}
