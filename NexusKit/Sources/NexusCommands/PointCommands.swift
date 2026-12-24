import ArgumentParser
import Foundation
import NexusCore
import NexusIPC

// nexus db point and nexus db export (docs/plan-database-export.md). They follow the site or the
// workspace of the current folder, as the other nexus db commands do.
struct PointDatabaseOptions: ParsableArguments {
    @Option(help: "The host of a site or a workspace. The default is the site or the workspace of the current folder.") var site: String?
    @Option(help: "The database, for a site with more than one. The default is the default connection of the site.") var database: String?
    @Option(help: "An instance instead of a site, as nexus db list shows it. Give the database with --database.") var instance: String?

    func validate() throws {
        if instance != nil, database == nil {
            throw ValidationError("Give the database with --database, for example: nexus db point list --instance mysql-8.4 --database shop")
        }
    }

    func place(example: String) async throws -> (place: RestorePointPlace, site: String?) {
        if let instance, let database {
            return (RestorePointPlace(target: .server(.instance(instance), database: database), kind: try await kind(of: instance)), nil)
        }

        let target = try await siteTarget(host: site, example: example)
        let response = try await send(.restorePointTargets(host: target.siteHost, workspace: target.workspace?.name))

        guard case .restorePointPlaces(let places) = response else {
            try finish(response)
            throw ExitCode.failure
        }

        guard let place = database.map({ name in places.first { $0.target.displayName == name } }) ?? places.first else {
            let names = places.map(\.target.displayName)

            guard let database, !names.isEmpty else {
                try fail("Nexus finds no database of \(target.host) on a server of Nexus. Give one, for example: \(example) --instance mysql-8.4 --database shop")
            }

            try fail("\(target.host) has no database \(database). It has: \(names.joined(separator: ", ")).")
        }

        return (place, target.siteHost)
    }

    private func kind(of instance: String) async throws -> DatabaseKind? {
        let response = try await send(.databases)

        guard case .databases(let instances) = response else {
            try finish(response)
            throw ExitCode.failure
        }

        guard let found = instances.first(where: { $0.id == instance }) else {
            try fail("Nexus has no database instance \(instance). See: nexus db list")
        }

        return found.kind
    }

    func points(of target: RestorePointTarget) async throws -> [RestorePoint] {
        let response = try await send(.restorePoints(target))

        guard case .restorePoints(let list) = response else {
            try finish(response)
            throw ExitCode.failure
        }

        return list.points
    }

    // typed is a number or a name, and the newest point with that name counts.
    func point(_ typed: String?, of target: RestorePointTarget) async throws -> RestorePoint {
        let points = try await points(of: target)
        let name = target.displayName

        guard let typed else {
            guard let newest = points.first else {
                try fail("\(name) has no restore points. Save one with: nexus db point save")
            }

            if let problem = Self.problem(ofNewest: newest) {
                try fail(problem)
            }

            return newest
        }

        guard let point = points.first(where: { String($0.number) == typed }) ?? points.first(where: { $0.name == typed }) else {
            try fail("\(name) has no restore point \(typed). See: nexus db point list")
        }

        return point
    }

    // An older point has older data than the user expects. So Nexus never takes it by itself.
    static func problem(ofNewest point: RestorePoint) -> String? {
        let older = "To go back to an older one, give its number. See: nexus db point list"

        return switch point.state {
        case .ready: nil
        case .writing: "Nexus still makes the file of the newest restore point, \(point.number) \"\(point.name)\". Go back when it is ready. \(older)"
        case .failed(let message): "Nexus did not make the file of the newest restore point, \(point.number) \"\(point.name)\". \(message) \(older)"
        }
    }
}

extension Database {
    struct Point: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Saves the state of a database, and goes back to it, for example: nexus db point save \"Before the upgrade\"",
            discussion: "Nexus also saves a restore point by itself before a command that empties the development database, for example php artisan migrate:fresh. To run such a command without one, start it with NEXUS_RESTORE_POINT=off.",
            subcommands: [List.self, Save.self, Restore.self, Remove.self],
            defaultSubcommand: List.self
        )
    }
}

extension Database.Point {
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Lists the restore points of the database.")

        @OptionGroup var options: PointDatabaseOptions

        func run() async throws {
            let (place, _) = try await options.place(example: "nexus db point list --site shop.test")
            let points = try await options.points(of: place.target)

            if points.isEmpty {
                print("\(place.target.displayName) has no restore points. Save one with: nexus db point save")
                return
            }

            Self.table(points).forEach { print($0) }
        }

        static func table(_ points: [RestorePoint], now: Date = .now, calendar: Calendar = .current) -> [String] {
            let rows = points.map { point in
                [
                    String(point.number),
                    RestorePointText.savedShort(point.saved, now: now, calendar: calendar),
                    point.name,
                    size(point),
                    point.keptUntil.map { RestorePointText.dayAndMonth($0, calendar: calendar) } ?? "You remove it",
                ]
            }
            let all = [["#", "Saved", "Name", "Size", "Kept until"]] + rows
            let widths = all[0].indices.map { column in all.map { $0[column].count }.max() ?? 0 }

            return all.map { row in
                zip(row, widths).map { $0.padding(to: $1) }.joined(separator: "  ").trimmingCharacters(in: .whitespaces)
            }
        }

        // A point that is a clone shares its data with the database.
        private static func size(_ point: RestorePoint) -> String {
            switch point.state {
            case .ready: point.bytes.map(SaveBeforeCommand.size) ?? "-"
            case .writing: "Not ready"
            case .failed: "Failed"
            }
        }
    }

    struct Save: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Saves a restore point, for example: nexus db point save \"Before the upgrade\"")

        @Argument(help: "A name for the restore point.") var name: String?
        @OptionGroup var options: PointDatabaseOptions

        func run() async throws {
            let (place, site) = try await options.place(example: "nexus db point save --site shop.test")
            print("Nexus saves a restore point of \(place.target.displayName) now.")

            let response = try await send(.saveRestorePoint(place.target, name: name, site: site))

            guard case .restorePointSaved(let saved) = response else {
                try finish(response)
                return
            }

            print("Restore point \(saved.point.number) is saved. It took \(SaveBeforeCommand.seconds(saved.seconds)).")

            if saved.point.state == .writing {
                print("Nexus still makes its file. You can go back to it when that is ready. See: nexus db point list")
            }

            if let notice = saved.point.notice {
                print(notice)
            }

            print("Go back with: nexus db point restore \(saved.point.number)")
        }
    }

    struct Restore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Goes back to a restore point, for example: nexus db point restore 4",
            discussion: "Without a number or a name, Nexus goes back to the newest restore point. Nexus saves the state of now first, so you can undo this."
        )

        @Argument(help: "The number or the name that nexus db point list shows.") var typed: String?
        @Flag(name: .shortAndLong, help: "Goes back without a question.") var yes = false
        @OptionGroup var options: PointDatabaseOptions

        func run() async throws {
            let (place, _) = try await options.place(example: "nexus db point restore --site shop.test")
            let point = try await options.point(typed, of: place.target)

            print("\"\(point.name)\": \(RestorePointText.question(point)) Nexus saves the state of now first.")

            if !yes {
                guard isatty(STDIN_FILENO) == 1 else {
                    try fail("Add --yes to go back without a question.")
                }

                print("Go back? [y/N] ", terminator: "")
                fflush(stdout)

                guard ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased()) else {
                    print("Nothing changed.")
                    return
                }
            }

            let response = try await send(.goBackToRestorePoint(id: point.id))

            guard case .wentBack(let result) = response else {
                try finish(response)
                return
            }

            // PostgreSQL keeps its old database, so that save takes no time of its own.
            if result.savingSeconds > 0 {
                print("Saving the state of now. It took \(SaveBeforeCommand.seconds(result.savingSeconds)).")
            }

            print("Going back. It took \(SaveBeforeCommand.seconds(result.seconds)).")

            if let notice = result.point.notice {
                print(notice)
            }

            if let undo = result.undo {
                print("To undo this: nexus db point restore \(undo.number)")
            }
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Removes a restore point, for example: nexus db point remove 3")

        @Argument(help: "The number or the name that nexus db point list shows.") var typed: String
        @OptionGroup var options: PointDatabaseOptions

        func run() async throws {
            let (place, _) = try await options.place(example: "nexus db point remove 3 --site shop.test")
            let point = try await options.point(typed, of: place.target)

            try finish(try await send(.removeRestorePoint(id: point.id)))
        }
    }
}

extension Database {
    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Writes a database to a file that also loads without Nexus, for example: nexus db export shop",
            discussion: "Without --to, the file goes into the current folder with the name of the database and the date. The end of the file name gives the format: .sql.gz or .sql for MySQL, MariaDB and PostgreSQL, .dump for pg_restore, .archive.gz for MongoDB, and .sqlite for SQLite. Load the file into an empty database."
        )

        @Argument(help: "The database. The default is the default connection of the site or the workspace.") var name: String?
        @Option(name: .customLong("to"), help: "The file, for example ~/Downloads/shop.sql.gz.") var file: String?
        @Option(help: "The number of a restore point, as nexus db point list shows it. The default is the database of now.") var point: Int?
        @Flag(help: "Replaces a file that exists.") var force = false
        @OptionGroup var options: PointDatabaseOptions

        func run() async throws {
            var options = options
            options.database = name ?? options.database

            let (place, _) = try await options.place(example: "nexus db export --site shop.test")
            let formats = ExportFormat.formats(of: place.kind)

            guard let format = file.map({ Self.format(of: $0, in: formats) }) ?? formats.first else {
                try fail("Nexus cannot write \(place.target.displayName) to this kind of file. Use a name that ends with \(EnglishList.joined(formats.map { ".\($0.fileExtension)" }, conjunction: "or")).")
            }

            let path = absolutePath(file ?? RestorePointText.exportName(place.target, format: format))

            guard force || !FileManager.default.fileExists(atPath: path) else {
                try fail("\(path) exists already. Give another file with --to, or replace this one with --force.")
            }

            var source = DatabaseExport.Source.database(place.target)

            if let point {
                source = .restorePoint(id: try await options.point(String(point), of: place.target).id)
            }

            print("Nexus writes \(place.target.displayName) to a file now. A large database can take some minutes.")

            let response = try await send(.exportDatabase(DatabaseExport(source: source, file: path, format: format)))

            guard case .exported(let exported) = response else {
                try finish(response)
                return
            }

            print("\(exported.file) is ready (\(SaveBeforeCommand.size(exported.bytes))).")

            if let notice = exported.notice {
                print(notice)
            }

            if let command = exported.loadCommand {
                print("Load it with: \(command)")
            }
        }

        // The longest end wins, because .sql.gz and .archive.gz both end with .gz.
        static func format(of file: String, in formats: [ExportFormat]) -> ExportFormat? {
            formats.filter { file.lowercased().hasSuffix(".\($0.fileExtension)") }.max { $0.fileExtension.count < $1.fileExtension.count }
        }
    }
}
