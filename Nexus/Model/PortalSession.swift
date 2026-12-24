import AppKit
import NexusCore
import NexusSupervisor

// Portal shows the sessions of Haven and opens no folder by itself. So Nexus starts a session in the
// folder with the command of Haven, and then opens the link of that session in Portal.
enum PortalSession {
    static let portalIdentifier = "nl.roodfruit.portal"
    private static let havenIdentifier = "nl.roodfruit.haven"

    private struct Started: Decodable {
        let id: String
    }

    enum Problem: LocalizedError {
        case noHaven
        case noSession

        var errorDescription: String? {
            switch self {
            case .noHaven: "Portal needs Haven on this Mac to open a folder. Install Haven, and try again."
            case .noSession: "Haven did not start a session in this folder. Open Haven, and try again."
            }
        }
    }

    static func isPortal(_ app: URL) -> Bool {
        Bundle(url: app)?.bundleIdentifier == portalIdentifier
    }

    @MainActor
    static func open(_ folder: URL, in portal: URL) async throws {
        guard let haven = NSWorkspace.shared.urlForApplication(withBundleIdentifier: havenIdentifier) else {
            throw Problem.noHaven
        }

        let output = try await CommandRunner.run(startCommand(haven: haven, folder: folder, environment: ProcessInfo.processInfo.environment))

        guard let link = link(in: output.standardOutput) else {
            throw Problem.noSession
        }

        try await NSWorkspace.shared.open([link], withApplicationAt: portal, configuration: NSWorkspace.OpenConfiguration())
    }

    // The session gets the environment of this command. The commands of Nexus have no SHELL, and
    // Haven would then start zsh for a user of another shell.
    static func startCommand(haven: URL, folder: URL, environment: [String: String]) -> Command {
        let kept = ["SHELL", "USER", "LOGNAME", "SSH_AUTH_SOCK"]

        return Command(
            executable: haven.appending(path: "Contents/Helpers/haven"),
            arguments: ["start", "--directory", folder.path(percentEncoded: false), "--detached", "--json"],
            environment: environment.filter { kept.contains($0.key) },
            workingDirectory: folder
        )
    }

    static func link(in output: String) -> URL? {
        guard let started = try? JSONDecoder().decode(Started.self, from: Data(output.utf8)), !started.id.isEmpty else {
            return nil
        }

        var link = URLComponents()
        link.scheme = "portal"
        link.host = "session"
        link.path = "/\(started.id)"
        return link.url
    }
}
