import Foundation
import Testing
@testable import NexusCore

struct ComposerPHPTests {
    @Test(arguments: [
        ("^8.2", "8.5.1", true),
        ("^8.2", "8.1.30", false),
        ("^8.2", "9.0.0", false),
        ("~8.4.0", "8.4.15", true),
        ("~8.4.0", "8.5.0", false),
        ("~8.2", "8.5.0", true),
        (">=8.1 <8.4", "8.3.27", true),
        (">=8.1 <8.4", "8.4.0", false),
        (">=8.1,<8.4", "8.4.0", false),
        (">= 8.1", "8.5.0", true),
        ("^7.4 || ^8.0", "8.3.1", true),
        ("^7.4|^8.0", "7.3.9", false),
        ("8.2.*", "8.2.28", true),
        ("8.2.*", "8.3.0", false),
        ("8.1 - 8.3", "8.3.20", true),
        ("8.1 - 8.3", "8.4.0", false),
        ("*", "8.5.0", true),
        ("^8.2@dev", "8.6.0RC1", true),
        ("8.2", "8.2.28", false),
        ("!=8.3.0", "8.3.0", false),
    ])
    func aConstraintAllowsTheVersionsOfComposer(constraint: String, version: String, allowed: Bool) {
        #expect(ComposerConstraint(constraint)?.allows(version) == allowed)
    }

    @Test(arguments: ["dev-main", "^", ">=", "8.2 as 8.1"])
    func aConstraintThatNexusCannotReadGivesNothing(constraint: String) {
        #expect(ComposerConstraint(constraint) == nil)
    }

    private let installed = [PHPVersion(line: "8.3", version: "8.3.27"), PHPVersion(line: "8.4", version: "8.4.15"), PHPVersion(line: "8.5", version: "8.5.1")]
    private let offered = [PHPVersion(line: "8.2", version: "8.2.30"), PHPVersion(line: "8.3", version: "8.3.27"), PHPVersion(line: "8.4", version: "8.4.15"), PHPVersion(line: "8.5", version: "8.5.1"), PHPVersion(line: "8.6", version: "8.6.0")]

    private func composer(_ constraint: String, packages: [(String, String)] = [], platform: String? = nil) -> ComposerPHP {
        ComposerPHP(requirements: [.init(source: "composer.json", constraint: constraint)] + packages.map { .init(source: "\($0.0) in composer.lock", constraint: $0.1) }, platform: platform)
    }

    @Test func theDefaultPHPWinsWhenItFits() {
        let choice = composer("^8.2").choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice == PHPChoice(line: "8.5", reason: "composer.json asks for ^8.2", refusal: nil, fit: .installed))
    }

    @Test func otherwiseTheNewestPHPThatFitsWins() {
        let choice = composer("^8.1 <8.5").choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice.line == "8.4")
        #expect(choice.reason == "composer.json asks for ^8.1 <8.5")
        #expect(choice.fit == .installed)
    }

    @Test func aPackageInTheLockFileCanRefuseTheDefault() {
        let choice = composer("^8.1", packages: [("old/package", ">=8.1 <8.4")]).choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice.line == "8.3")
        #expect(choice.reason == "old/package in composer.lock asks for >=8.1 <8.4")
        #expect(choice.refusal?.source == "old/package in composer.lock")
    }

    @Test func thePlatformOfComposerWinsWhenItFits() {
        let choice = composer("^8.2", platform: "8.3.0").choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice.line == "8.3")
        #expect(choice.reason == "composer.json sets PHP 8.3.0")
    }

    @Test func aPHPThatIsNotInstalledIsOfferedForTheInstall() {
        let choice = composer("~8.6.0").choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice == PHPChoice(line: "8.5", reason: "composer.json asks for ~8.6.0", refusal: .init(source: "composer.json", constraint: "~8.6.0"), fit: .afterInstall("8.6")))
    }

    @Test func withoutAPHPOfNexusTheDefaultStays() {
        let choice = composer("^7.4").choose(installed: installed, offered: offered, preferred: "8.5")

        #expect(choice.line == "8.5")
        #expect(choice.fit == .none)
    }

    @Test func theFilesOfTheProjectGiveTheRequirements() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "Composer PHP \(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "app/public", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: ".git"), withIntermediateDirectories: true)
        try Data(#"{"require":{"php":"^8.2","laravel/framework":"^12.0"},"config":{"platform":{"php":"8.3.0"}}}"#.utf8).write(to: root.appending(path: "app/composer.json"))
        try Data(#"{"packages":[{"name":"a/b","require":{"php":">=8.1"}},{"name":"c/d","require":{"php":"dev-main"}}],"packages-dev":[{"name":"e/f","require":{"php":"<8.6"}}]}"#.utf8).write(to: root.appending(path: "app/composer.lock"))

        let composer = ComposerPHP.read(from: app)
        let outside = ComposerPHP.read(from: root)

        #expect(composer?.requirements.map(\.text) == ["composer.json asks for ^8.2", "a/b in composer.lock asks for >=8.1", "e/f in composer.lock asks for <8.6"])
        #expect(composer?.platform == "8.3.0")
        #expect(outside == nil)
    }
}
