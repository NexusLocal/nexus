import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor

// nexus homebrew-uninstall. The recipe of Nexus in its Homebrew tap runs it before Homebrew removes
// the app. Homebrew alone would leave the DNS files, the root CA and the background services.
// NexusCLI.main runs it before the parser, so it is not in nexus --help.
//
// Homebrew runs this step also at an upgrade and a reinstall, and it does not tell the step which
// command runs (tested with Homebrew 7.0.22). So the arguments of the brew process decide. With an
// unknown command nothing goes away.
//
// A test gives its own values, so it never reaches the nexusd or the settings of this Mac.
struct HomebrewUninstall {
    static let name = "homebrew-uninstall"
    private static let removals: Set<String> = ["uninstall", "remove", "rm", "untap"]

    let brew: [String]?
    let hasSystemFiles: Bool
    let send: (NexusRequest) async throws -> NexusResponse
    let removeSettings: () -> Void
    var pause: Duration = .milliseconds(300)

    static func ofThisProcess() -> HomebrewUninstall {
        HomebrewUninstall(
            brew: ProcessArguments.arguments(of: getppid()),
            hasSystemFiles: HostName.devTLDs.contains { ResolverFile.owner(of: ResolverFile.folder.appending(path: $0)) == .nexus },
            send: { try await NexusClient().send($0) },
            removeSettings: { UserDefaults.standard.removePersistentDomain(forName: NexusIdentifiers.app) }
        )
    }

    func run() async -> Int32 {
        guard Self.removesTheApp(brew: brew) else {
            return 0
        }

        // print waits in its buffer until the end, because the output goes to Homebrew.
        if hasSystemFiles {
            write("Nexus removes its DNS files, its root CA and its background services. macOS can ask for your password to remove the trust setting.")
        }

        do {
            switch try await send(.uninstall) {
            case .done(let message), .doneWithNotice(let message):
                print(message)
            case .failure(let message):
                return fail("\(message)\nHomebrew did not remove the app. Run the removal in Homebrew again.")
            default:
                return fail("The background service of Nexus gave an unknown answer. Run nexus uninstall. Then run the removal in Homebrew again.")
            }
        } catch NexusClientError.daemonNotRunning where !hasSystemFiles {
            return 0
        } catch {
            return fail("\(ErrorText.plain(error))\nThe DNS files and the root CA of Nexus are still on this Mac. So Homebrew does not remove the app yet. Run the removal in Homebrew again after that.")
        }

        await waitUntilNexusdIsGone()
        removeSettings()
        return 0
    }

    // The arguments are those of Ruby: its options, the file brew.rb and then the command.
    static func removesTheApp(brew: [String]?) -> Bool {
        guard let brew, let file = brew.firstIndex(where: { $0.hasSuffix("/brew.rb") }) else {
            return false
        }

        return brew[(file + 1)...].first { !$0.hasPrefix("-") }.map(removals.contains) ?? false
    }

    // nexusd removes its background items a second after its answer, and it needs the app for that.
    private func waitUntilNexusdIsGone() async {
        for _ in 0 ..< 50 {
            try? await Task.sleep(for: pause)

            guard (try? await send(.status)) != nil else {
                return
            }
        }
    }

    private func fail(_ message: String) -> Int32 {
        write(message)
        return 1
    }

    private func write(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }
}
