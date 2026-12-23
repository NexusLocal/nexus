import Foundation
import NexusIPC
import Testing
@testable import NexusCommands

struct HomebrewUninstallTests {
    private static let ruby = ["/opt/homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby", "-W1", "--disable=gems,rubyopt", "/opt/homebrew/Library/Homebrew/brew.rb"]
    private static let removal = ruby + ["uninstall", "--cask", "nexus-app"]

    // Stands in for nexusd and for the saved settings of the app.
    private final class FakeMac {
        var requests: [NexusRequest] = []
        var settingsRemoved = false
        private var answers: [Result<NexusResponse, NexusClientError>]

        init(_ answers: [Result<NexusResponse, NexusClientError>]) {
            self.answers = answers
        }

        func answer(_ request: NexusRequest) throws -> NexusResponse {
            requests.append(request)
            return try answers.removeFirst().get()
        }
    }

    private func run(_ mac: FakeMac, brew: [String]? = removal, hasSystemFiles: Bool = true) async -> Int32 {
        await HomebrewUninstall(
            brew: brew,
            hasSystemFiles: hasSystemFiles,
            send: { try mac.answer($0) },
            removeSettings: { mac.settingsRemoved = true },
            pause: .zero
        ).run()
    }

    @Test(arguments: [["uninstall", "--cask", "nexus-app"], ["rm", "nexus-app"], ["remove", "nexus-app"], ["--verbose", "uninstall", "nexus-app"], ["untap", "--force", "nexuslocal/tap"]])
    func aRemovalInHomebrewCounts(command: [String]) {
        #expect(HomebrewUninstall.removesTheApp(brew: Self.ruby + command))
    }

    @Test(arguments: [["upgrade"], ["upgrade", "--cask", "nexus-app"], ["reinstall", "--cask", "nexus-app"], ["install", "--cask", "uninstall"], ["bundle"], []])
    func anotherCommandOfHomebrewIsNoRemoval(command: [String]) {
        #expect(!HomebrewUninstall.removesTheApp(brew: Self.ruby + command))
    }

    @Test func aParentThatIsNotHomebrewIsNoRemoval() {
        #expect(!HomebrewUninstall.removesTheApp(brew: nil))
        #expect(!HomebrewUninstall.removesTheApp(brew: ["/bin/zsh", "-c", "nexus homebrew-uninstall uninstall"]))
    }

    @Test func anUpgradeChangesNothing() async {
        let mac = FakeMac([])

        let status = await run(mac, brew: Self.ruby + ["upgrade"])

        #expect(status == 0)
        #expect(mac.requests.isEmpty)
        #expect(!mac.settingsRemoved)
    }

    @Test func aRemovalWaitsUntilNexusdIsGone() async {
        let mac = FakeMac([.success(.done(message: "Nexus removed its root CA.")), .success(.done(message: "")), .failure(.daemonNotRunning("gone"))])

        let status = await run(mac)

        #expect(status == 0)
        #expect(mac.requests == [.uninstall, .status, .status])
        #expect(mac.settingsRemoved)
    }

    @Test func aRemovalThatFailsStopsHomebrew() async {
        let mac = FakeMac([.success(.failure(message: "Nexus did not remove its root CA."))])

        let status = await run(mac)

        #expect(status == 1)
        #expect(!mac.settingsRemoved)
    }

    @Test func aNexusThatNeverRanLetsHomebrewGoOn() async {
        let mac = FakeMac([.failure(.daemonNotRunning("no service"))])

        let status = await run(mac, hasSystemFiles: false)

        #expect(status == 0)
        #expect(!mac.settingsRemoved)
    }

    @Test func withoutNexusdTheSystemFilesStopHomebrew() async {
        let mac = FakeMac([.failure(.daemonNotRunning("no service"))])

        let status = await run(mac, hasSystemFiles: true)

        #expect(status == 1)
        #expect(!mac.settingsRemoved)
    }
}
