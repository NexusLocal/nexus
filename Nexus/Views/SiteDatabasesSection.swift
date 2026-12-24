import NexusCore
import NexusIPC
import NexusMCP
import SwiftUI

// The database connections of a Laravel site, from the configuration of the application (owner,
// 2026-11-07). The design is the section "Databases" of the frame "Site" in nexus.pen, with the menus
// of "Site Databases Section · Restore points". A connection to a server outside Nexus has no Open
// button and no menu, because Nexus does not know its account. A file of SQLite has its own row. The row
// "tests" and the warning of the design "Site Databases Section · Test database" show the database
// of the tests. A workspace has its own database, so only the main folder gets them.
struct SiteDatabasesSection: View {
    @Environment(AppModel.self) private var model
    let site: SiteItem

    @State private var databases: [SiteDatabase]?
    @State private var files: [RestorePointPlace] = []
    @State private var problem: String?
    @State private var tests: TestDatabaseCheck?
    @State private var projectFolder: URL?
    @State private var choosesTestDatabase = false
    @State private var activations = 0

    private var warnsAboutTests: Bool {
        tests?.usesDevelopmentDatabase == true && !model.keepsTestDatabase(of: site)
    }

    var body: some View {
        Section {
            if let problem {
                MessageText("Nexus cannot read the connections of the application. \(problem)")
            } else if let databases {
                ForEach(databases, id: \.connection) { database in
                    row(database)
                }

                ForEach(files, id: \.target.key) { file in
                    fileRow(file)
                }

                if databases.isEmpty, files.isEmpty {
                    Text("The application uses no database.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Checking…")
                    .foregroundStyle(.secondary)
            }

            if let tests {
                if warnsAboutTests {
                    testsWarning(tests)
                } else {
                    testsRow(tests)
                }
            }
        } header: {
            Text("Databases")
        } footer: {
            Text("Nexus finds these connections in the configuration of the application. \"Open\" uses the app of Settings > Databases > Open with. The … button has the restore points, the import and the export.\(tests != nil && !warnsAboutTests ? " \"tests\" is the database of the tests." : "")")
        }
        .sheet(isPresented: $choosesTestDatabase) {
            if let tests, let projectFolder {
                TestDatabaseSheet(site: site, folder: projectFolder, check: tests, server: testServer) { action in
                    Task {
                        await model.apply(action, to: site)
                        await load()
                    }
                }
            }
        }
        .task(id: "\(site.host) \(site.php) \(site.folder) \(model.databaseInstancePorts) \(model.useNexusChanges) \(activations)") {
            await load()
        }
        // A change of the .env happens in another app. So the list loads again when Nexus becomes
        // the active app. A new id stops the load that runs.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activations += 1
        }
    }

    private func row(_ database: SiteDatabase) -> some View {
        let service = database.instance.flatMap(model.service)
        let name = database.database.isEmpty ? "No database name" : database.database
        let place = service.flatMap { service in
            database.database.isEmpty ? nil : RestorePointPlace(target: .server(.instance(service.id), database: database.database), kind: service.kind.databaseKind, connection: database.connection)
        }

        return LabeledContent {
            DatabaseRowControls(place: place, text: "\(name) on \(service?.name ?? address(of: database))", site: site.host) {
                if let service {
                    OpenDatabaseButton(kind: service.kind, url: service.databaseURL(database.database.isEmpty ? nil : database.database))
                }
            }
        } label: {
            Text(database.connection)
                .font(.system(.body, design: .monospaced))
        }
        .labeledContentStyle(.rowValue)
    }

    private func fileRow(_ place: RestorePointPlace) -> some View {
        LabeledContent {
            DatabaseRowControls(place: place, text: shownPath(of: place), site: site.host) {
                Button("Show in Finder") {
                    if case .file(let path) = place.target {
                        model.showInFinder(path)
                    }
                }
            }
        } label: {
            Text(place.connection ?? "sqlite")
                .font(.system(.body, design: .monospaced))
        }
        .labeledContentStyle(.rowValue)
    }

    // The path from the folder of the project, for example database/database.sqlite.
    private func shownPath(of place: RestorePointPlace) -> String {
        guard case .file(let path) = place.target else {
            return place.target.displayName
        }

        let folder = RealPath.of(projectFolder ?? URL(filePath: (site.folder as NSString).expandingTildeInPath, directoryHint: .isDirectory))
        return path.hasPrefix("\(folder)/") ? String(path.dropFirst(folder.count + 1)) : (path as NSString).abbreviatingWithTildeInPath
    }

    private func address(of database: SiteDatabase) -> String {
        database.port.map { "\(database.host):\($0)" } ?? database.host
    }

    // The Nexus server of the development database. Nil for a database on another server or in a
    // SQLite file. The sheet then offers no database of a server.
    private var testServer: ServiceVersion? {
        (databases ?? []).first { $0.database == tests?.developmentDatabase && $0.instance != nil }?.instance.flatMap(model.service)
    }

    private func testsWarning(_ tests: TestDatabaseCheck) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.statusOrange)

            Text("The tests use \(tests.developmentDatabaseLabel), your development database. A test that resets the database removes your local data.")
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)

            Button("Choose test database…") {
                choosesTestDatabase = true
            }
        }
        .padding(10)
        .background(Color.warningBackground, in: .rect(cornerRadius: 8))
    }

    private func testsRow(_ tests: TestDatabaseCheck) -> some View {
        let server = tests.onDevelopmentServer ? testServer?.name : nil
        let value: String = switch tests.kind {
        case .development: "\(tests.developmentDatabaseLabel), the development database"
        case .sqliteMemory: "SQLite in memory, from \(tests.source)"
        case .separate: "\(tests.database ?? "Another database")\(server.map { " on \($0)" } ?? ""), from \(tests.source)"
        }

        return LabeledContent {
            HStack {
                Text(value)
                    .foregroundStyle(tests.usesDevelopmentDatabase ? Color.orangeText : .secondary)
                    .rowValue()

                Button("Change…") {
                    choosesTestDatabase = true
                }
            }
        } label: {
            Text(verbatim: "tests")
                .font(.system(.body, design: .monospaced))
        }
        .labeledContentStyle(.rowValue)
    }

    private func load() async {
        let siteFolder = URL(filePath: site.folder, directoryHint: .isDirectory)
        async let check = Task.detached { () -> (URL, TestDatabaseCheck?) in
            let project = NexusCore.ProjectFolder.projectFolderURL(ofSiteFolder: siteFolder)
            return (project, TestDatabaseCheck.check(projectFolder: project))
        }.value
        let found = await model.siteDatabases(of: site)
        // The answer of the list above is in the cache of nexusd now, so this one does not start PHP again.
        let places = await model.restorePointPlaces(host: site.host, workspace: nil)
        files = ((try? places.get()) ?? []).filter { $0.kind == nil }
        (projectFolder, tests) = await check

        if tests?.usesDevelopmentDatabase != true {
            model.setKeepsTestDatabase(false, of: site)
        }

        switch found {
        case .success(let found):
            databases = found
            problem = nil
        case .failure(let failure):
            databases = []
            problem = failure.message
        }
    }
}
