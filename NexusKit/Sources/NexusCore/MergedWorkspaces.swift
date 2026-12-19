import Foundation

// Merged workspaces (owner, 2026-12-18, issue #23). Nexus removes a workspace by itself only when
// its branch is merged into the main branch and "Remove" of Settings > Workspaces has a time. A
// merge counts when a merge of the branch into the main branch changes nothing. So a squash merge
// and a rebase merge count too. The design is the section "Merged workspaces" of "Settings
// Workspaces" in nexus.pen.
public enum MergedWorkspaces {
    public static let sectionTitle = "Merged workspaces"
    public static let rowTitle = "Remove"
    public static let footer = "After the branch of a workspace is merged into the main branch, Nexus removes the workspace with its folder. The branch stays. A workspace with changes that are not committed also stays. Nexus sees a merge after the next git fetch or git pull."

    // The line in the sheet of the old workspaces, while "Remove" is on Never.
    public static let sheetLine = "Nexus can remove merged workspaces by itself. Settings > Workspaces."

    // nexusd looks this often. So "At once after the merge" removes within this time.
    public static let checkEvery: TimeInterval = 900

    // nexusd keeps the commands of a workspace in memory. After its start it does not know the
    // commands of before. So a choice with a time removes nothing in the first hour.
    public static let waitAfterStart: TimeInterval = 3600

    // A message of an alert or a notification must stay short, also with 50 workspaces (owner,
    // 2026-12-19). The other names are a count. nexus workspace remove --merged --dry-run shows
    // each one.
    public static let namesInAText = 3

    public static func title(host: String) -> String {
        "Merged workspaces of \(host)"
    }

    // "Nexus removed 2 merged workspaces: ticket-101 and ticket-104. The branches stay."
    public static func notificationBody(names: [String]) -> String {
        "Nexus removed \(Count.text(names.count, "merged workspace")): \(shortList(names)). \(names.count == 1 ? "The branch stays." : "The branches stay.")"
    }

    public static func confirmationTitle(count: Int) -> String {
        "Remove \(Count.text(count, "merged workspace")) now?"
    }

    // sites holds the names of the workspaces that go for each host. A workspace without databases
    // gets no dump. So that sentence goes when no workspace has a database.
    public static func confirmationMessage(choice: MergedWorkspaceRemoval, sites: [(host: String, names: [String])], dumpDays: Int?, hasDatabases: Bool) -> String {
        let count = sites.reduce(0) { $0 + $1.names.count }
        let one = count == 1
        let list = sites.count == 1 ? shortList(sites[0].names) : siteCounts(sites)
        let folders = one ? "git removes its folder with all its files." : "git removes their folders with all their files."
        let branches = one ? "The branch stays." : "The branches stay."
        let dump = hasDatabases ? " \(OldWorkspaces.dumpSentence(of: one ? "its databases" : "their databases", dumpDays: dumpDays))" : ""

        return "With \"\(choice.title)\", Nexus removes \(one ? "this workspace" : "these workspaces") now: \(list). \(folders) \(branches)\(dump)"
    }

    // "ticket-101, ticket-104, ticket-118 and 47 more"
    static func shortList(_ names: [String]) -> String {
        guard names.count > namesInAText else {
            return EnglishList.joined(names)
        }

        return "\(names.prefix(namesInAText).joined(separator: ", ")) and \(names.count - namesInAText) more"
    }

    // More sites give a count for each site and no names: "50 of shop.test and 12 of blog.test".
    // Many sites give one count: "70 of 5 sites".
    static func siteCounts(_ sites: [(host: String, names: [String])]) -> String {
        guard sites.count > namesInAText else {
            return EnglishList.joined(sites.map { "\($0.names.count) of \($0.host)" })
        }

        return "\(sites.reduce(0) { $0 + $1.names.count }) of \(sites.count) sites"
    }

    // The line of the activity log before a removal that nobody asked for.
    public static func activityLine(name: String, reason: String) -> String {
        "Nexus removes the workspace \(name) by itself. \(reason)"
    }

    public static func keptLine(name: String, reason: String) -> String {
        "The workspace \(name) stays. \(reason)"
    }

    // "shop.test  fix  goes: The branch fix is merged into main."
    public static func verdictText(goes: Bool, reason: String) -> String {
        "\(goes ? "goes" : "stays"): \(reason)"
    }

    public static let noneText = "No workspace has a merged branch that Nexus can remove."
    public static let neverText = "\"Remove\" of the merged workspaces is on Never. So Nexus removes none by itself."
}

// Why the rule for merged workspaces lets a workspace go, or why the workspace stays.
public enum MergedWorkspaceReason {
    public static func merged(branch: String, main: String) -> String {
        "The branch \(branch) is merged into \(main)."
    }

    public static func mergedAndFolderGone(branch: String, main: String) -> String {
        "The branch \(branch) is merged into \(main). Its folder is gone."
    }

    public static func noCommitsAndOld(branch: String, days: Int) -> String {
        "The branch \(branch) has no commits. The workspace has no activity for \(Count.text(days, "day"))."
    }

    public static func noCommits(branch: String, days: Int) -> String {
        "The branch \(branch) has no commits yet. Nexus removes such a workspace after \(Count.text(days, "day")) without activity."
    }

    public static func notMerged(branch: String, main: String) -> String {
        "The branch \(branch) is not merged into \(main)."
    }

    public static func activity(_ date: Date, now: Date) -> String {
        "Its last activity was \(WorkspaceActivity.age(of: date, now: now))."
    }

    public static func changes(_ count: Int) -> String {
        "\(Count.text(count, "change")) \(count == 1 ? "is" : "are") not committed."
    }

    public static func gitProblem(_ text: String) -> String {
        "git cannot read the worktree: \(text)"
    }

    public static func mergeProblem(_ text: String) -> String {
        "git cannot check the merge: \(text)"
    }

    public static let setsUp = "Nexus sets it up now."
    public static let keptAwake = "\"Stop when idle\" is off for this workspace."
    public static let hasLink = "It has a public link."
    public static let inUse = "Nexus works in it now."
    public static let noActivity = "Nexus does not know its last activity."
    public static let afterStart = "Nexus started less than 1 hour ago. It does not know the commands of before that start."
    public static let noBranch = "Its worktree is on no branch."
    public static let noMainBranch = "The main checkout is on no branch."
    public static let notListed = "git does not list its worktree."
    public static let submodules = "It has submodules. git does not remove a worktree with submodules."
    public static let folderAndParentGone = "Its folder and the folder above it are gone. Their disk can come back."
}
