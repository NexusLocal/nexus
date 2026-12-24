import ArgumentParser
import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusSupervisor

// The restore point before a command that empties the development database, for example php artisan
// migrate:fresh (owner, 2026-12-23). The application itself tells which database the command uses,
// with the same PHP, the same options and the same environment. All texts go to the error output,
// because a script can read the output of the command.
struct SaveBeforeCommand {
    let tool: ProjectTool
    let arguments: [String]
    let command: ToolCommand
    // The environment that the command gets.
    let environment: [String: String]

    // Throws after a save that failed. The command must not run then.
    func run() async throws {
        guard let found = DatabaseCommand.find(tool, arguments), !DatabaseCommand.isOff(in: environment), environment[BackgroundProcessMarker.name] == nil else {
            return
        }

        guard let check = await check(found), let database = await database(for: check) else {
            return
        }

        let name = database.target.displayName
        write("Nexus saves a restore point of \(name) first (\(Self.size(database.bytes))).", terminator: "")

        do {
            let response = try await NexusClient().send(.saveBeforeCommand(database, command: found.name))

            guard case .restorePointSaved(let saved) = response else {
                try stop(name, reason: Self.reason(in: response))
            }

            write(" It took \(Self.seconds(saved.seconds)).")

            if let notice = saved.point.notice {
                write(notice)
            }

            if saved.point.state == .writing {
                write("Nexus still makes its file. You can go back to it when that is ready.")
            }

            write("Go back with: nexus db point restore \(saved.point.number)\n")
        } catch let error as ExitCode {
            throw error
        } catch {
            try stop(name, reason: ErrorText.plain(error))
        }
    }

    private func stop(_ name: String, reason: String) throws -> Never {
        write("\n\nNexus could not save a restore point of \(name). \(reason)")
        write("The command did not run, and \(name) did not change.\n")
        write("To run it without a restore point:")
        write("  \(DatabaseCommand.environmentKey)=off \(([tool.rawValue] + arguments).map(ShellWord.quoted).joined(separator: " "))")
        throw ExitCode.failure
    }

    private static func reason(in response: NexusResponse) -> String {
        if case .failure(let message) = response {
            return message
        }

        return NexusResponse.olderNexusdText
    }

    // An older nexusd does not know the request, and it never saved anything before a command.
    private func database(for check: CommandCheck) async -> CommandDatabase? {
        guard let response = try? await NexusClient().send(.prepareCommand(check)) else {
            return nil
        }

        switch response {
        case .commandDatabase(let database):
            return database
        case .failure(let message):
            write("Nexus saves no restore point, because it could not look at the database. \(message)")
            return nil
        default:
            return nil
        }
    }

    // MARK: The database of the command

    private func check(_ found: DatabaseCommand) async -> CommandCheck? {
        do {
            return tool == .wp ? try await wordPressCheck(found) : try await laravelCheck(found)
        } catch {
            // The command needs the same configuration. So it stops with the same problem.
            write("Nexus saves no restore point, because it could not see which database this command uses. \(ErrorText.plain(error))")
            return nil
        }
    }

    private func laravelCheck(_ found: DatabaseCommand) async throws -> CommandCheck? {
        let current = FileManager.default.currentDirectoryPath
        let folder = URL(filePath: ToolArguments.folder(of: tool, in: arguments, currentFolder: current) ?? current, directoryHint: .isDirectory)

        guard let artisan = DatabaseCommand.artisanArguments(arguments), let root = LaravelProject.root(containing: folder) else {
            return nil
        }

        let probe = ConfigurationProbe(php: URL(filePath: command.executable), environment: environment)
        return CommandCheck(command: found, folder: RealPath.of(root), laravel: try await probe.connection(ofArtisan: artisan, root: root))
    }

    private struct WordPressConstant: Decodable {
        let name: String
        let value: String
    }

    // WP-CLI reads wp-config.php without a connection to the database.
    private func wordPressCheck(_ found: DatabaseCommand) async throws -> CommandCheck? {
        let options = arguments.filter { argument in ["--path=", "--url=", "--require="].contains { argument.hasPrefix($0) } }
        let list = WordPressCore.arguments(options + ["config", "list", "DB_NAME", "DB_HOST", "--format=json"], core: command.wordPressCore, environment: environment, home: FileManager.default.homeDirectoryForCurrentUser)
        let output = try await CommandRunner.run(Command(executable: URL(filePath: command.executable), arguments: command.arguments + list, environment: environment))

        // A plugin or a notice of PHP can write lines before the answer.
        guard let line = output.standardOutput.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("[") }),
              let constants = try? JSONDecoder().decode([WordPressConstant].self, from: Data(line.utf8)),
              let database = constants.first(where: { $0.name == "DB_NAME" })?.value,
              let host = constants.first(where: { $0.name == "DB_HOST" })?.value else {
            throw ValidationError("WP-CLI gave no DB_NAME and DB_HOST.")
        }

        let folder = ToolArguments.folder(of: tool, in: arguments, currentFolder: FileManager.default.currentDirectoryPath) ?? FileManager.default.currentDirectoryPath
        return CommandCheck(command: found, folder: folder, wordPress: CommandCheck.WordPress(database: database, host: host))
    }

    // MARK: Text

    private func write(_ text: String, terminator: String = "\n") {
        FileHandle.standardError.write(Data((text + terminator).utf8))
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func seconds(_ seconds: Double) -> String {
        String(format: "%.1f s", seconds)
    }
}
