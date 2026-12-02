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
}
