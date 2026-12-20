import AppKit
import NexusCore
import NexusIPC
import SwiftUI

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(AppModel.self) private var model
    @Environment(BackgroundServices.self) private var background
    @Environment(AppUpdater.self) private var updater
    @State private var listHeight: CGFloat = 0

    // The list shows every service. The switch of a stopped service can then start it. Above
    // eight rows the list scrolls. This keeps the panel small. RowGroup gives each row 36 points
    // and puts a line of 1 point between two rows.
    private let maximumListHeight: CGFloat = 8 * 36 + 7

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: NexusVariant.current.name)
                        .fontWeight(.semibold)
                    Text(model.runningSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    NSApplication.shared.activate()
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
            }

            if let version = updater.reminder.version {
                UpdateNotice(version: version) {
                    updater.showWaitingUpdate()
                }
            }

            switch model.nexusdProblem {
            case .unreachable(let problem):
                Notice(text: "Nexus cannot reach its background service", detail: problem) {
                    Button("Open…") {
                        background.helper.openLoginItemsSettings()
                    }
                }
            case .otherVersion(let problem):
                Notice(text: "Nexus cannot read its background service", detail: problem) {
                    Button("Start again") {
                        Task { await model.restartNexusd(from: .menuBar) }
                    }
                    .disabled(model.restartsForNewBuild)
                }
            case nil:
                EmptyView()
            }

            if let approval = background.approvalNeeded {
                Notice(text: "Nexus needs your approval", detail: approval) {
                    Button("Open…") {
                        background.helper.openLoginItemsSettings()
                    }
                }
            }

            ForEach(model.blockedServices, id: \.service.id) { blocked in
                Notice(text: "\(blocked.service.name): port \(blocked.holder.port) is in use", detail: blocked.service.problem?.detail ?? "") {
                    Button("Fix…") {
                        open()
                        model.sheet = .portInUse(service: blocked.service.id, holder: blocked.holder)
                    }
                }
            }

            if let failure = model.failure, failure.place == .menuBar {
                Notice(text: failure.title, detail: ErrorDetails.split(failure.message).text, showsDetail: true) {
                    if ErrorDetails.split(failure.message).id != nil {
                        Button("Details…") {
                            open()
                            model.failure = nil
                            model.errorReport = ErrorReport(message: failure.message, title: failure.title, place: .window)
                        }
                    }

                    Button("Close", systemImage: "xmark") {
                        model.failure = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }

            // The public links (owner, 2026-11-17). This is an exception to D5, because the links
            // are few and each one must stay visible. The design puts them above the services.
            if !model.activePublicLinks.isEmpty {
                MenuBarPublicLinks {
                    open()
                    model.selection = .overview
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Services")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    RowGroup {
                        ForEach(model.services) { service in
                            HStack(spacing: 8) {
                                StatusDot(health: service.health)
                                Text(service.name)
                                Spacer()
                                Text(service.shortPortSummary)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                ServiceSwitch(service: service, place: .menuBar)
                                    .controlSize(.mini)
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(listHeight, maximumListHeight))
                .scrollBounceBehavior(.basedOnSize)
            }

            ForEach(model.activities) { activity in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(activity.shortTitle)
                            .font(.callout)
                        Spacer()
                        Text(activity.progress, format: .percent.precision(.fractionLength(0)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: activity.progress)
                }
            }

            HStack {
                Button {
                    open()
                } label: {
                    Text("Open Nexus")
                        .frame(maxWidth: .infinity)
                }

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("Quit")
                        .frame(maxWidth: .infinity)
                }
                .keyboardShortcut("q")
            }
            .controlSize(.large)
        }
        .padding(12)
        .frame(width: 320)
    }

    private func open() {
        openWindow(id: MainWindow.id)
        NSApplication.shared.activate()
    }
}

// The update that waits while Nexus has no Dock icon (design "Menu Bar Panel · Update available").
// The button brings the window of Sparkle to the front.
private struct UpdateNotice: View {
    let version: String
    let show: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(NexusVariant.current.name) \(version) is available", systemImage: "arrow.triangle.2.circlepath")
                .fontWeight(.semibold)
                .foregroundStyle(Color.accentText)

            Text("Your sites stop for a few seconds.")
                .font(.callout)

            HStack {
                Spacer()

                Button("Update…", action: show)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentSoft, in: .rect(cornerRadius: 10))
    }
}

// One line in the panel. The tooltip has the full text, or the panel shows it under the line.
private struct Notice<Actions: View>: View {
    let text: String
    let detail: String
    var showsDetail = false
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: showsDetail ? .top : .center) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.statusOrange)

            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .lineLimit(1)

                if showsDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(detail)

            Spacer()
            actions
        }
        .padding(10)
        .background(Color.warningBackground, in: .rect(cornerRadius: 8))
    }
}
