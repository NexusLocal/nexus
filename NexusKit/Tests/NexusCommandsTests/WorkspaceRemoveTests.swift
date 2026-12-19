import NexusIPC
import Testing
@testable import NexusCommands

struct WorkspaceRemoveTests {
    private static let start = "Nexus starts the removal of the workspace fix."
    private static let withDump = "\(start) It writes a dump of each database first. A dump of a large database can take some minutes."
    private static let database = WorkspaceDatabaseInfo(name: "shop", instance: "mysql-8.4", port: 42_003)
    private static let withoutServer = WorkspaceDatabaseInfo(name: "shop", instance: "mysql-8.4", port: nil)

    @Test(arguments: [
        (true, [database], withDump),
        (false, [database], start),
        (true, [], start),
        (true, [withoutServer], start),
    ])
    func theStartLineNamesTheDumpOnlyWhenNexusWritesOne(writesDumps: Bool, databases: [WorkspaceDatabaseInfo], line: String) {
        let workspace = WorkspaceInfo(name: "fix", worktree: "/w/fix", folder: "/w/fix", databases: databases)

        #expect(WorkspaceCommand.Remove.startText(of: workspace, writesDumps: writesDumps) == line)
    }

    private static let merged = MergedWorkspaceList(workspaces: [
        MergedWorkspace(host: "shop.test", name: "fix", goes: true, reason: "The branch fix is merged into main."),
        MergedWorkspace(host: "shop.test", name: "draft", goes: false, reason: "1 change is not committed."),
    ], warnings: ["fix: php artisan queue:clear failed."], dumpDays: 7)

    @Test func theDryRunPrintsEachWorkspaceWithGoesOrTheReasonWhyItStays() {
        let host = "shop.test".padding(toLength: 28, withPad: " ", startingAt: 0)
        let fix = "fix".padding(toLength: 28, withPad: " ", startingAt: 0)
        let draft = "draft".padding(toLength: 28, withPad: " ", startingAt: 0)

        #expect(WorkspaceCommand.Remove.lines(of: Self.merged, removed: false) == [
            "\(host) \(fix) goes: The branch fix is merged into main.",
            "\(host) \(draft) stays: 1 change is not committed.",
            "warning: fix: php artisan queue:clear failed.",
        ])
        #expect(WorkspaceCommand.Remove.lines(of: Self.merged, removed: true).first == "\(host) \(fix) removed: The branch fix is merged into main.")
    }

    @Test func aListWithoutAWorkspaceThatGoesSaysSo() {
        let none = MergedWorkspaceList(workspaces: [MergedWorkspace(host: "shop.test", name: "draft", goes: false, reason: "1 change is not committed.")], dumpDays: nil)

        #expect(WorkspaceCommand.Remove.lines(of: none, removed: false).last == "No workspace has a merged branch that Nexus can remove.")
        #expect(WorkspaceCommand.Remove.lines(of: MergedWorkspaceList(workspaces: [], dumpDays: nil), removed: false) == ["Nexus has no workspaces here."])
    }

    @Test func mergedTakesNoNameAndTheDryRunNeedsMerged() throws {
        let merged = try #require(try NexusCommand.parseAsRoot(["workspace", "remove", "--merged", "--dry-run", "--all"]) as? WorkspaceCommand.Remove)

        #expect(merged.merged)
        #expect(merged.dryRun)
        #expect(merged.all)
        #expect(throws: (any Error).self) { try NexusCommand.parseAsRoot(["workspace", "remove", "fix", "--merged"]) }
        #expect(throws: (any Error).self) { try NexusCommand.parseAsRoot(["workspace", "remove", "--merged", "--force"]) }
        #expect(throws: (any Error).self) { try NexusCommand.parseAsRoot(["workspace", "remove", "fix", "--dry-run"]) }
    }
}
