import ArgumentParser
import NexusCore
import Testing
@testable import NexusCommands

struct Group12CommandTests {
    private func parse(_ arguments: [String]) throws -> any ParsableCommand {
        try NexusCommand.parseAsRoot(arguments)
    }

    @Test func aRetryTakesTheHostAndTheNameOnlyTheNameOrNothing() throws {
        let both = try #require(try parse(["workspace", "retry", "shop.test", "fix", "--new-commands"]) as? WorkspaceCommand.Retry)
        let name = try #require(try parse(["workspace", "retry", "fix", "--site", "shop.test"]) as? WorkspaceCommand.Retry)
        let none = try #require(try parse(["workspace", "retry"]) as? WorkspaceCommand.Retry)

        #expect(both.names == ["shop.test", "fix"])
        #expect(both.newCommands)
        #expect(name.names == ["fix"])
        #expect(name.site == "shop.test")
        #expect(none.names.isEmpty)
        #expect(!none.newCommands)
        #expect(throws: (any Error).self) { try parse(["workspace", "retry", "a", "b", "c"]) }
    }

    @Test func theSiteCommandsTakeNoHost() throws {
        let edit = try #require(try parse(["site", "edit", "--php", "8.5"]) as? SiteCommand.Edit)
        let lines = try #require(try parse(["site", "lines"]) as? SiteCommand.Lines)
        let mail = try #require(try parse(["site", "mail"]) as? SiteCommand.Mail)
        let wordPress = try #require(try parse(["site", "wordpress"]) as? SiteCommand.WordPress)
        let env = try #require(try parse(["workspace", "env"]) as? WorkspaceCommand.Env)
        let useNexus = try #require(try parse(["site", "use-nexus", "--yes"]) as? SiteCommand.UseNexus)

        #expect(edit.host == nil)
        #expect(lines.host == nil)
        #expect(mail.host == nil)
        #expect(wordPress.host == nil)
        #expect(env.host == nil)
        #expect(useNexus.host == nil)
        #expect(useNexus.yes)
    }

    @Test func theWorkspaceSettingsTakeTheirValues() throws {
        let settings = try #require(try parse(["workspace", "settings", "--dumps", "off", "--stop-idle-after", "never", "--worktree-place", "beside_project", "--old-after", "7"]) as? WorkspaceCommand.Settings)

        #expect(settings.dumps == .off)
        #expect(settings.stopIdleAfter == .never)
        #expect(settings.worktreePlace == .besideProject)
        #expect(settings.oldAfter == 7)
        #expect(WorkspaceIdleTime(argument: "60") == .oneHour)
        #expect(WorkspaceIdleTime(argument: "7") == nil)
    }

    @Test func theWorkspaceSettingsShowEachValue() {
        let lines = WorkspaceCommand.Settings.lines(of: WorkspaceSettings(dumpsBeforeRemoval: false))

        #expect(lines.first == "Dumps before removal  off")
        #expect(lines.contains("Dump days             7 days"))
        #expect(lines.contains("Worktree place        in_project"))
        #expect(lines.last == "Remove merged         Never")
    }

    @Test func theChoiceForMergedWorkspacesIsNeverAtOnceOrATime() throws {
        let settings = try #require(try parse(["workspace", "settings", "--remove-merged", "5d"]) as? WorkspaceCommand.Settings)

        #expect(settings.removeMerged == .fiveDays)
        #expect(MergedWorkspaceRemoval(argument: "never") == .never)
        #expect(MergedWorkspaceRemoval(argument: "at-once") == .atOnce)
        #expect(MergedWorkspaceRemoval(argument: "1h") == .oneHour)
        #expect(MergedWorkspaceRemoval(argument: "2d") == nil)
        #expect(MergedWorkspaceRemoval.allValueStrings == ["never", "at-once", "1h", "1d", "3d", "5d", "7d"])
        #expect(WorkspaceCommand.Settings.lines(of: WorkspaceSettings(removeMergedAfter: .fiveDays)).last == "Remove merged         After 5 days without activity")
    }
}
