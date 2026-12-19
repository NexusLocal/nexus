import Foundation
import NexusCore

// One workspace in an answer about the merged workspaces (owner, 2026-12-18, issue #23). goes is
// true for a workspace that the rule lets go, and after a removal for a workspace that is gone.
// reason tells why. refused is true when the rule let the workspace go and git did not remove it.
// host is the first host of the first site of the project.
public struct MergedWorkspace: Codable, Sendable, Equatable, Identifiable {
    public let host: String
    public let name: String
    public let goes: Bool
    public let reason: String
    public let hasDatabases: Bool
    public let refused: Bool

    public var id: String { "\(host)\n\(name)" }

    public init(host: String, name: String, goes: Bool, reason: String, hasDatabases: Bool = false, refused: Bool = false) {
        self.host = host
        self.name = name
        self.goes = goes
        self.reason = reason
        self.hasDatabases = hasDatabases
        self.refused = refused
    }
}

// The workspaces of one site or of each site, in the order of the sites. warnings holds the
// commands before removal that failed. dumpDays is nil when a removal writes no dump.
public struct MergedWorkspaceList: Codable, Sendable, Equatable {
    public let workspaces: [MergedWorkspace]
    public let warnings: [String]
    public let dumpDays: Int?

    public init(workspaces: [MergedWorkspace], warnings: [String] = [], dumpDays: Int?) {
        self.workspaces = workspaces
        self.warnings = warnings
        self.dumpDays = dumpDays
    }

    public var going: [MergedWorkspace] {
        workspaces.filter(\.goes)
    }

    // The names of the workspaces that go, for each host, in the order of the list.
    public var goingBySite: [(host: String, names: [String])] {
        going.reduce(into: []) { sites, workspace in
            if let index = sites.firstIndex(where: { $0.host == workspace.host }) {
                sites[index].names.append(workspace.name)
            } else {
                sites.append((workspace.host, [workspace.name]))
            }
        }
    }
}

// A notification about the workspaces that Nexus removed by itself. The names are in alphabetical
// order.
public struct MergedWorkspacesNotice: Codable, Sendable, Equatable {
    public let host: String
    public let names: [String]

    public init(host: String, names: [String]) {
        self.host = host
        self.names = names
    }
}
