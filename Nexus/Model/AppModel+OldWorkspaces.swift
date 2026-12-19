import AppKit
import NexusCore
import NexusIPC

// Old workspaces (owner, 2026-11-15). nexusd decides which notification is due and keeps its time
// in its state. The switch "When workspaces are old" of Settings > General is a setting of the app.
// While it is off, the app does not ask. macOS shows no notification while Nexus is the active
// app. So the app asks only while another app is active. The next hour tries again.
extension AppModel {
    static let oldWorkspacesCheck: Duration = .seconds(3600)

    func watchOldWorkspaces() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.oldWorkspacesCheck)
                await self?.notifyOldWorkspaces()
                await self?.notifyMergedRemovals()
            }
        }
    }

    // nexusd removed merged workspaces by itself (owner, 2026-12-18, issue #23). It names each
    // removal one time. So the app asks only while macOS can show the notification. The switch is
    // the switch of the old workspaces.
    func notifyMergedRemovals() async {
        guard isLive, AppPreference.isOn(AppPreference.notifyOldWorkspaces), !NSApplication.shared.isActive else {
            return
        }

        guard case .answer(.mergedWorkspaceNotices(let notices)) = await outcome(of: .mergedWorkspaceNotices) else {
            return
        }

        for notice in notices {
            Notifier.post(MergedWorkspaces.title(host: notice.host), MergedWorkspaces.notificationBody(names: notice.names), target: .site(host: notice.host), setting: AppPreference.notifyOldWorkspaces)
        }
    }

    // A workspace of the last list is gone. nexusd can have removed it by itself. It notes the
    // names after the last worktree of one removal is gone. So the question waits a moment.
    func notifyRemovedWorkspaces(from previous: SiteList?, to list: SiteList) {
        let names = { (list: SiteList) in
            Set(list.sites.flatMap { site in (site.workspaces ?? []).map { "\(site.hosts.first ?? "") \($0.name)" } })
        }

        guard let previous, !names(previous).isSubset(of: names(list)) else {
            return
        }

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.notifyMergedRemovals()
        }
    }

    private func notifyOldWorkspaces() async {
        guard isLive, AppPreference.isOn(AppPreference.notifyOldWorkspaces), !NSApplication.shared.isActive else {
            return
        }

        guard case .answer(.oldWorkspaceNotices(let notices)) = await outcome(of: .oldWorkspaceNotices) else {
            return
        }

        for notice in notices {
            Notifier.post(OldWorkspaces.title(host: notice.host), OldWorkspaces.notificationBody(names: notice.names, days: notice.days), target: .oldWorkspaces(site: notice.host), setting: AppPreference.notifyOldWorkspaces)
        }
    }

    // The sheet closes at once. The rows show "Removing" until git removed the worktrees. The dumps
    // then show in the activity list.
    func removeOldWorkspaces(_ names: [String], of host: String) {
        guard let site = site(host) else {
            return
        }

        let workspaces = site.workspaces.filter { names.contains($0.name) }

        guard !workspaces.isEmpty else {
            return
        }

        removeAndShowRefusals(workspaces, of: site)
    }
}
