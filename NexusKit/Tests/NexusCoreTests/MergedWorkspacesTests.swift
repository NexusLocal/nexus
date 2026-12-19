import Foundation
import Testing
@testable import NexusCore

struct MergedWorkspacesTests {
    @Test(arguments: [
        (MergedWorkspaceRemoval.never, "Never", "never", nil as TimeInterval?),
        (.atOnce, "At once after the merge", "at-once", 0),
        (.oneHour, "After 1 hour without activity", "1h", 3600),
        (.oneDay, "After 1 day without activity", "1d", 86_400),
        (.threeDays, "After 3 days without activity", "3d", 3 * 86_400),
        (.fiveDays, "After 5 days without activity", "5d", 5 * 86_400),
        (.sevenDays, "After 7 days without activity", "7d", 7 * 86_400),
    ])
    func eachChoiceSaysWhatItsTimeCountsFrom(choice: MergedWorkspaceRemoval, title: String, argument: String, wait: TimeInterval?) {
        #expect(choice.title == title)
        #expect(choice.argument == argument)
        #expect(choice.wait == wait)
    }

    @Test func thePickerStartsWithNeverAndGoesFromShortToLong() {
        #expect(MergedWorkspaceRemoval.allCases == [.never, .atOnce, .oneHour, .oneDay, .threeDays, .fiveDays, .sevenDays])
    }

    @Test func settingsFromBeforeTheChoiceRemoveNoWorkspace() throws {
        let older = try JSONDecoder().decode(WorkspaceSettings.self, from: Data(#"{"dumpDays":3,"stopIdleAfter":60}"#.utf8))
        let unknown = try JSONDecoder().decode(WorkspaceSettings.self, from: Data(#"{"removeMergedAfter":45}"#.utf8))
        let chosen = try JSONDecoder().decode(WorkspaceSettings.self, from: JSONEncoder().encode(WorkspaceSettings(removeMergedAfter: .fiveDays)))

        #expect(older.removeMergedAfter == .never)
        #expect(older.dumpDays == 3)
        #expect(unknown.removeMergedAfter == .never)
        #expect(chosen.removeMergedAfter == .fiveDays)
        #expect(WorkspaceSettings().removeMergedAfter == .never)
    }

    @Test func theNotificationNamesTheWorkspacesAndTheBranches() {
        #expect(MergedWorkspaces.title(host: "shop.test") == "Merged workspaces of shop.test")
        #expect(MergedWorkspaces.notificationBody(names: ["fix"]) == "Nexus removed 1 merged workspace: fix. The branch stays.")
        #expect(MergedWorkspaces.notificationBody(names: ["a", "b", "c"]) == "Nexus removed 3 merged workspaces: a, b and c. The branches stay.")
    }

    @Test func aLongListNamesThreeWorkspacesAndCountsTheRest() {
        let names = (1...50).map { "w\($0)" }
        let sites = (1...5).map { (host: "site\($0).test", names: Array(names.prefix($0 * 2))) }

        #expect(MergedWorkspaces.shortList(names) == "w1, w2, w3 and 47 more")
        #expect(MergedWorkspaces.shortList(Array(names.prefix(3))) == "w1, w2 and w3")
        #expect(MergedWorkspaces.notificationBody(names: names) == "Nexus removed 50 merged workspaces: w1, w2, w3 and 47 more. The branches stay.")
        #expect(MergedWorkspaces.siteCounts(Array(sites.prefix(2))) == "2 of site1.test and 4 of site2.test")
        #expect(MergedWorkspaces.siteCounts(sites) == "30 of 5 sites")
    }

    @Test func theConfirmationStaysShortWithFiftyWorkspaces() {
        let names = (101...150).map { "ticket-\($0)" }
        let message = MergedWorkspaces.confirmationMessage(choice: .fiveDays, sites: [("shop.test", names)], dumpDays: 7, hasDatabases: true)

        #expect(message == "With \"After 5 days without activity\", Nexus removes these workspaces now: ticket-101, ticket-102, ticket-103 and 47 more. git removes their folders with all their files. The branches stay. Nexus keeps a dump of their databases in the trash for 7 days.")
    }

    @Test func theConfirmationNamesTheChoiceTheWorkspacesAndTheDump() {
        let one = MergedWorkspaces.confirmationMessage(choice: .atOnce, sites: [("shop.test", ["fix"])], dumpDays: 7, hasDatabases: true)
        let more = MergedWorkspaces.confirmationMessage(choice: .fiveDays, sites: [("shop.test", ["fix", "draft"]), ("blog.test", ["old"])], dumpDays: nil, hasDatabases: true)
        let noDatabases = MergedWorkspaces.confirmationMessage(choice: .oneDay, sites: [("shop.test", ["fix", "draft"])], dumpDays: 7, hasDatabases: false)

        #expect(MergedWorkspaces.confirmationTitle(count: 1) == "Remove 1 merged workspace now?")
        #expect(MergedWorkspaces.confirmationTitle(count: 3) == "Remove 3 merged workspaces now?")
        #expect(one == "With \"At once after the merge\", Nexus removes this workspace now: fix. git removes its folder with all its files. The branch stays. Nexus keeps a dump of its databases in the trash for 7 days.")
        #expect(more == "With \"After 5 days without activity\", Nexus removes these workspaces now: 2 of shop.test and 1 of blog.test. git removes their folders with all their files. The branches stay. Nexus drops their databases without a dump.")
        #expect(noDatabases == "With \"After 1 day without activity\", Nexus removes these workspaces now: fix and draft. git removes their folders with all their files. The branches stay.")
    }

    @Test func theReasonsAreWholeSentences() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(MergedWorkspaceReason.merged(branch: "fix", main: "main") == "The branch fix is merged into main.")
        #expect(MergedWorkspaceReason.notMerged(branch: "fix", main: "main") == "The branch fix is not merged into main.")
        #expect(MergedWorkspaceReason.changes(1) == "1 change is not committed.")
        #expect(MergedWorkspaceReason.changes(3) == "3 changes are not committed.")
        #expect(MergedWorkspaceReason.activity(now.addingTimeInterval(-7200), now: now) == "Its last activity was 2 hours ago.")
        #expect(MergedWorkspaces.activityLine(name: "fix", reason: "The branch fix is merged into main.") == "Nexus removes the workspace fix by itself. The branch fix is merged into main.")
        #expect(MergedWorkspaces.verdictText(goes: true, reason: "The branch fix is merged into main.") == "goes: The branch fix is merged into main.")
        #expect(MergedWorkspaces.verdictText(goes: false, reason: "1 change is not committed.") == "stays: 1 change is not committed.")
    }
}
