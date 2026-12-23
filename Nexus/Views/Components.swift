import AppKit
import NexusCore
import NexusIPC
import SwiftUI

// A box of rows with a line between them, for the screens that cannot use a grouped Form.
struct RowGroup<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }

            Group(subviews: content) { rows in
                VStack(spacing: 0) {
                    ForEach(rows.indices, id: \.self) { index in
                        if index > 0 {
                            Divider()
                                .padding(.leading, 12)
                        }

                        rows[index]
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                    }
                }
            }
            .background(.fill.quaternary, in: .rect(cornerRadius: 10))
        }
    }
}

struct MonoText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(.body, design: .monospaced))
            .lineLimit(1)
    }
}

struct PathText: View {
    let path: String

    init(_ path: String) {
        self.path = path
    }

    var body: some View {
        Text(path)
            .foregroundStyle(.secondary)
            .rowValue(.middle)
            .help(path)
    }
}

// A key of a .env with its new value, in a sheet that asks before Nexus changes the .env. "Use
// Nexus…" shows the old value before an arrow, on the row of its key. Each value keeps one line,
// gets "…" in its middle when the row is too narrow, and shows all of its text in a tooltip. A
// short new value keeps its whole width. "Send mail to Nexus…" marks a key that gets a new line.
struct EnvKeyRow: View {
    private enum OldValue {
        case hidden(isNew: Bool)
        case shown(String?)
    }

    private let key: String
    private let oldValue: OldValue
    private let newValue: String?

    init(_ change: EnvValueChange) {
        key = change.key
        oldValue = .shown(change.oldValue)
        newValue = change.newValue
    }

    init(_ change: EnvKeyChange) {
        key = change.key
        oldValue = .hidden(isNew: change.isNew)
        newValue = change.value
    }

    var body: some View {
        switch oldValue {
        case .shown(let old):
            LabeledContent {
                HStack(spacing: 6) {
                    oneLineValue(old, missing: "New line", style: AnyShapeStyle(.tertiary))
                        .rowValue(.middle)

                    Image(systemName: "arrow.right")
                        .foregroundStyle(.tertiary)

                    oneLineValue(newValue, missing: "Removed", style: AnyShapeStyle(.primary))
                }
            } label: {
                keyLabel
            }
            .labeledContentStyle(.rowValue)
        case .hidden(let isNew):
            LabeledContent {
                HStack {
                    if isNew {
                        Text("New line")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let newValue, !newValue.isEmpty {
                        Text(verbatim: newValue)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    } else {
                        Text("Empty")
                            .foregroundStyle(.tertiary)
                    }
                }
            } label: {
                keyLabel
            }
        }
    }

    private var keyLabel: some View {
        Text(verbatim: key)
            .font(.system(.body, design: .monospaced))
    }

    // nil and an empty value get a word instead of the value, in the color of the old value.
    @ViewBuilder
    private func oneLineValue(_ text: String?, missing: String, style: AnyShapeStyle) -> some View {
        if let text, !text.isEmpty {
            Text(verbatim: text)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(style)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(text)
        } else {
            Text(text == nil ? missing : "Empty")
                .foregroundStyle(.tertiary)
        }
    }
}

extension View {
    // A form puts a value on a second line when the value is wider than the row. This value has no
    // width of its own, so it stays on the row of its label. It takes the free width of the row and
    // ends in "…" only when that width is too small. So it grows and shrinks with the window.
    func rowValue(_ truncation: Text.TruncationMode = .tail) -> some View {
        lineLimit(1)
            .truncationMode(truncation)
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .trailing)
    }
}

// The automatic style of a form gives a value without a width of its own about half of the row.
// So a short value next to a button ended in "…" while the row had free width. This style gives
// the value all the width that the label does not use. A long label, for example a long branch
// name, ends in "…" before it pushes the buttons out of the row. A button is taller than a line of
// text. The automatic style lets the button reach into the padding of the row, and so does this
// style. So a row with a button keeps the height of the other rows.
struct RowValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
                .lineLimit(1)
                .layoutPriority(1)

            configuration.content
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.vertical, -2)
        }
    }
}

extension View {
    // A button alone on a row of a form, for example "Add app…", sits at the right side. The
    // buttons of the other rows are there too. Without the negative padding, the row was taller
    // than a row with text.
    func trailingInRow() -> some View {
        frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.vertical, -4)
    }

    // The row of a workspace or a database that a click on a notification can mark. The target is
    // also the scroll id of the row. A grouped form on macOS 27 does not show listRowBackground.
    // The form puts 10 points above and below the content of a row. The section cuts the color at
    // its sides.
    func rowMark(_ row: NotificationTarget, marked: NotificationTarget?) -> some View {
        background {
            if row == marked {
                Color.accentSelection
                    .padding(.horizontal, -20)
                    .padding(.vertical, -10)
            }
        }
        .id(row)
    }
}

extension ScrollViewProxy {
    // A form needs its first layout before it can scroll to a row.
    func scrollAfterLayout(to id: some Hashable, anchor: UnitPoint) async {
        guard (try? await Task.sleep(for: .milliseconds(100))) != nil else {
            return
        }

        scrollTo(id, anchor: anchor)
    }
}

extension LabeledContentStyle where Self == RowValueStyle {
    static var rowValue: RowValueStyle {
        RowValueStyle()
    }
}

// A field for a host, a command or an address: one line of monospaced text without corrections.
struct CodeField: View {
    let title: String
    @Binding var text: String
    var prompt: String?
    var width: CGFloat = 220

    var body: some View {
        TextField(title, text: $text, prompt: prompt.map { Text($0) })
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.leading)
            .font(.system(.body, design: .monospaced))
            .plainTextInput()
            .frame(width: width)
    }
}

// The notes under the settings of a Node.js app and a proxy site (D67).
enum SiteKindNote {
    static func proxy(url: String) -> String {
        "nginx sends \(url) to this address with HTTPS. Start the server yourself. This works for every language, for example Python, Go or Ruby."
    }

    // A proxy address without its scheme, for a short title.
    static func shortAddress(_ address: String) -> String {
        address.replacingOccurrences(of: "^https?://", with: "", options: .regularExpression)
    }
}

struct PortField: View {
    @Binding var port: Int
    @State private var text = ""

    var body: some View {
        TextField("Port", text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .font(.system(.body, design: .monospaced))
            .frame(width: 72)
            .digitsOnly($text)
            .onChange(of: port, initial: true) {
                text = String(port)
            }
            .onChange(of: text) {
                guard let value = Int(text) else {
                    return
                }

                guard value <= 65535 else {
                    text = String(port)
                    return
                }

                if value > 0, value != port {
                    port = value
                }
            }
    }
}

extension View {
    // Removes every character that is not a digit, also from pasted text.
    func digitsOnly(_ text: Binding<String>, maxLength: Int = 5) -> some View {
        onChange(of: text.wrappedValue) {
            let digits = String(text.wrappedValue.filter { $0.isASCII && $0.isNumber }.prefix(maxLength))

            if digits != text.wrappedValue {
                text.wrappedValue = digits
            }
        }
    }

    func plainTextInput() -> some View {
        writingToolsBehavior(.disabled)
            .autocorrectionDisabled()
    }
}

// The field keeps the new number until nexusd sends the new port. A refused port stays in the
// field, so the user can correct it.
struct PortRow: View {
    let title: String
    let port: Int
    let change: (Int) -> Void
    @State private var newPort: Int?

    var body: some View {
        LabeledContent(title) {
            HStack {
                PortField(port: Binding(get: { newPort ?? port }, set: { newPort = $0 }))
                Button("Change") {
                    if let newPort {
                        change(newPort)
                    }
                }
                .disabled(newPort == nil || newPort == port)
            }
        }
        .onChange(of: port) {
            newPort = nil
        }
    }
}

// A box with an icon, a title, details and buttons. A warning is orange. The result of an action,
// for example of "Check for updates", has its own icon and background.
struct NoticeBanner<Details: View, Actions: View>: View {
    let systemImage: String
    let color: Color
    let background: AnyShapeStyle
    let title: String
    @ViewBuilder let details: Details
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(color)

            // The fonts are explicit, because a Section footer gives its content a smaller font.
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                details
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            actions
        }
        .padding(12)
        .background(background, in: .rect(cornerRadius: 10))
    }
}

// The result of an action that went well, for example "Check for updates", "Find agents" or
// "Restart". It stays until the user clicks OK or leaves the screen.
struct DoneBanner: View {
    let title: String
    let message: String
    let dismiss: () -> Void

    var body: some View {
        NoticeBanner(systemImage: "checkmark.circle", color: .statusGreen, background: AnyShapeStyle(.fill.quaternary), title: title) {
            Text(message)
        } actions: {
            Button("OK", action: dismiss)
        }
    }
}

struct DoneMessage: Equatable {
    let title: String
    let message: String
}

// A form gives an empty section its own space. So a screen puts DoneBanner in the footer of an
// empty section, and only while the banner shows.
struct DoneSection: View {
    let done: DoneMessage
    let dismiss: () -> Void

    var body: some View {
        Section {
        } footer: {
            DoneBanner(title: done.title, message: done.message, dismiss: dismiss)
        }
    }
}

// The label of a toolbar button whose action takes a moment. The button shows a spinner and the
// busy title while the action runs. An example is "Checking…".
struct BusyLabel: View {
    let title: String
    let busyTitle: String
    let systemImage: String
    let busy: Bool

    var body: some View {
        if busy {
            Label {
                Text(busyTitle)
            } icon: {
                ProgressView()
                    .controlSize(.small)
            }
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

// A problem that the user must know about, in the orange box of the design ("Problem" on the
// Overview).
struct WarningBanner<Details: View, Actions: View>: View {
    let title: String
    @ViewBuilder let details: Details
    @ViewBuilder let actions: Actions

    var body: some View {
        NoticeBanner(systemImage: "exclamationmark.triangle", color: .statusOrange, background: AnyShapeStyle(Color.warningBackground), title: title, details: { details }, actions: { actions })
    }
}

extension WarningBanner where Details == Text {
    init(title: String, message: String, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, details: { Text(message) }, actions: actions)
    }
}

// One choice of a group, with a title and a line of detail, for example "One project" in the Add
// Site sheet.
struct ChoiceCard: View {
    let title: String
    let detail: String
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .fontWeight(.semibold)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? Color.accentSoft : Color.clear, in: .rect(cornerRadius: 10))
            .background(.fill.quaternary, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator), lineWidth: selected ? 1.5 : 1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct InfoBanner<Actions: View>: View {
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(Color.accentText)

            Text(text)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)

            actions
        }
        .padding(12)
        .background(Color.accentSoft, in: .rect(cornerRadius: 10))
    }
}

extension InfoBanner where Actions == EmptyView {
    init(text: String) {
        self.text = text
        self.actions = EmptyView()
    }
}

struct ToggleCell: View {
    let toggle: ToggleItem
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 6) {
            HelpName(name: toggle.name, help: toggle.help, isDimmed: !toggle.available)
            Spacer()
            // macOS draws a disabled switch that is on almost as an enabled one. The design
            // shows a switch that cannot change at 45 percent.
            Toggle(toggle.name, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(isLocked)
                .opacity(isLocked ? 0.45 : 1)
                .help(lockReason)
        }
    }

    private var isLocked: Bool {
        toggle.required || !toggle.available
    }

    private var lockReason: String {
        if !toggle.available {
            return toggle.help
        }

        return toggle.required ? "Always on" : ""
    }
}

// A name with an ⓘ. A tooltip shows its help on hover. A click shows the help at once. A dimmed
// name belongs to a locked switch.
struct HelpName: View {
    let name: String
    let help: String
    var isDimmed = false

    @State private var showsHelp = false

    var body: some View {
        HStack(spacing: 6) {
            MonoText(name)
                .foregroundStyle(isDimmed ? .tertiary : .primary)
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .imageScale(.small)
        }
        .contentShape(.rect)
        .onTapGesture {
            showsHelp.toggle()
        }
        .help(help)
        .popover(isPresented: $showsHelp, arrowEdge: .bottom) {
            Text(help)
                .frame(width: 260, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
        }
    }
}

// Extensions and modules in two columns. Two columns keep a long list short. A switch sends its
// change to nexusd and shows the asked state while nexusd works.
struct ToggleGrid: View {
    @Environment(AppModel.self) private var model
    let service: ServiceVersion

    var body: some View {
        let toggles = service.toggles

        ForEach(Array(stride(from: 0, to: toggles.count, by: 2)), id: \.self) { index in
            HStack(spacing: 24) {
                cell(toggles[index])

                if index + 1 < toggles.count {
                    cell(toggles[index + 1])
                } else {
                    Spacer()
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func cell(_ toggle: ToggleItem) -> some View {
        ToggleCell(toggle: toggle, isOn: Binding(
            get: { model.isToggleOn(toggle, of: service) },
            set: { model.setToggle(toggle, of: service, to: $0) }
        ))
    }
}

// Shows the newest 100 lines of a log file. The lines change while the service writes. Without a
// file, the section shows the lines of the sample data.
struct LogSection: View {
    let file: String?
    let sampleLines: [String]
    @State private var lines: [String] = []
    @State private var position = ScrollPosition(edge: .bottom)

    var body: some View {
        let shown = file == nil ? sampleLines : lines

        Section {
            ScrollView {
                Text(shown.isEmpty ? "No log lines yet." : shown.suffix(100).joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(shown.isEmpty ? .tertiary : .secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 96)
            .scrollPosition($position)
            .defaultScrollAnchor(.top, for: .alignment)
            .onChange(of: shown) {
                position.scrollTo(edge: .bottom)
            }
        } header: {
            HStack {
                Text("Log")
                Spacer()
                Button("Open log file") {
                    if let file {
                        NSWorkspace.shared.open(URL(filePath: file))
                    }
                }
                .disabled(file == nil)
            }
        } footer: {
            Text("The newest 100 lines. \"Open log file\" shows the full log.")
        }
        .task(id: file) {
            guard let file else {
                return
            }

            for await tail in LogTail.lines(of: URL(filePath: file)) {
                lines = tail
            }
        }
    }
}

// The last lines of a log file, again after each write. It reads only the end of the file. So a
// large log costs no time. It works off the main thread.
nonisolated enum LogTail {
    static func lines(of file: URL, count: Int = 100) -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let source = Watcher(file: file) {
                continuation.yield(read(file, count: count))
            }
            continuation.yield(read(file, count: count))
            continuation.onTermination = { _ in source.cancel() }
        }
    }

    static func read(_ file: URL, count: Int) -> [String] {
        Array(TerminalOutput.tailText(of: file, maximumBytes: 65_536).split(separator: "\n").map(String.init).suffix(count))
    }

    // A log can be replaced or truncated. So the watch starts again on the new file. After a
    // cancel no new watch starts, because only the cancel handler of a source closes its file.
    // The Logs screen watches each of its files with it too.
    final class Watcher: @unchecked Sendable {
        private let file: URL
        private let changed: @Sendable () -> Void
        private let queue = DispatchQueue(label: "nexus.log-tail")
        private var source: (any DispatchSourceFileSystemObject)?
        private var cancelled = false

        init(file: URL, changed: @escaping @Sendable () -> Void) {
            self.file = file
            self.changed = changed
            queue.async { self.watch() }
        }

        func cancel() {
            queue.async {
                self.cancelled = true
                self.source?.cancel()
                self.source = nil
            }
        }

        private func watch() {
            guard !cancelled else {
                return
            }

            let descriptor = open(file.path(percentEncoded: false), O_EVTONLY)
            guard descriptor >= 0 else {
                queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.watch() }
                return
            }

            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename], queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else {
                    return
                }

                self.changed()

                if !source.data.isDisjoint(with: [.delete, .rename]) {
                    source.cancel()
                    self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.watch() }
                }
            }
            source.setCancelHandler { close(descriptor) }
            self.source = source
            source.resume()
        }
    }
}

// The database apps are the apps of Settings > Databases that open this kind (D36): the apps
// that macOS knows for the link, and the apps that the user added. The primary action uses the
// app of "Open with". With "None", or without an app, the button copies the URL.
struct OpenDatabaseButton: View {
    @Environment(AppModel.self) private var model
    let kind: ServiceKind
    let url: URL?

    private var chosenApp: String {
        model.chosenDatabaseApp(for: kind)
    }

    var body: some View {
        let apps = model.databaseApps(for: kind)

        if let primaryApp = apps.first(where: { $0.name == chosenApp }) {
            openMenu(apps: apps, primaryApp: primaryApp)
        } else {
            Button("Copy URL") {
                copyToPasteboard(url?.absoluteString ?? "")
            }
            .fixedSize()
            .disabled(url == nil)
        }
    }

    private func openMenu(apps: [AppChoice], primaryApp: AppChoice) -> some View {
        Menu("Open") {
            Section("Open with") {
                ForEach(apps) { app in
                    Button(app == primaryApp ? "\(app.name) (default)" : app.name, systemImage: "cylinder.split.1x2") {
                        open(with: app)
                    }
                }
            }

            Divider()

            Button("Copy URL", systemImage: "link") {
                copyToPasteboard(url?.absoluteString ?? "")
            }

            Text(url?.absoluteString ?? "")
        } primaryAction: {
            open(with: primaryApp)
        }
        .fixedSize()
        .disabled(url == nil)
    }

    private func open(with app: AppChoice) {
        guard let url, let location = app.location else {
            return
        }

        NSWorkspace.shared.open([url], withApplicationAt: location, configuration: NSWorkspace.OpenConfiguration())
    }
}

// Starts or stops a service. It shows the asked state while nexusd works.
struct ServiceSwitch: View {
    @Environment(AppModel.self) private var model
    let service: ServiceVersion
    var place: ActionPlace = .window

    var body: some View {
        Toggle(service.name, isOn: Binding(
            get: { model.isSwitchedOn(service) },
            set: { model.setRunning($0, service: service, from: place) }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
    }
}

// The one way to remove a row of a list. A click removes the row at once, because a row holds only
// one short line. The icon is gray until the pointer is on it, so a list of rows stays calm.
struct RowRemoveButton: View {
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .foregroundStyle(isHovered ? Color.statusRed : Color.secondary)
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
        .onHover { isHovered = $0 }
    }
}

// Shows if nexusd has the text of a row. A saved row shows it for a moment, so the user sees that
// the save worked.
struct RowSaveState: View {
    let isSaved: Bool

    @State private var showsSaved = false

    var body: some View {
        Group {
            if !isSaved {
                Text("Not saved")
                    .foregroundStyle(Color.orangeText)
            } else if showsSaved {
                Label("Saved", systemImage: "checkmark")
                    .foregroundStyle(Color.greenText)
            }
        }
        .font(.system(.caption))
        .fixedSize()
        .onChange(of: isSaved) {
            showsSaved = isSaved
        }
        .task(id: showsSaved) {
            guard showsSaved else {
                return
            }

            try? await Task.sleep(for: .seconds(2))
            showsSaved = false
        }
    }
}

struct MoreMenu<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("More")
    }
}

// macOS blocks the notifications of Nexus when the user said no, or did not see the question.
// The note checks again when Nexus becomes the active app. So the note disappears when the user
// comes back from System Settings.
struct NotificationsBlockedNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading) {
            if model.notificationsBlocked {
                HStack {
                    Text("macOS blocks the notifications of Nexus. Allow them in System Settings > Notifications > Nexus.")
                        .foregroundStyle(Color.orangeText)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer()

                    Button("Open Notifications") {
                        if let link = Notifier.settingsLink {
                            NSWorkspace.shared.open(link)
                        }
                    }
                }
            }
        }
        .task {
            await model.checkNotificationPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.checkNotificationPermission() }
        }
    }
}

extension Date {
    // The hours and minutes, for example in "Nexus checked the package list at 14:32".
    var clockTime: String {
        formatted(date: .omitted, time: .shortened)
    }

    // The time with its seconds: "14:32:10". The entries of one request are seconds apart.
    var secondsTime: String {
        formatted(date: .omitted, time: .standard)
    }

    // The time of a row in a list, such as a mail or a request with dumps: the time today, then
    // "Yesterday", then the day.
    var listTime: String {
        if Calendar.current.isDateInToday(self) {
            return clockTime
        }

        if Calendar.current.isDateInYesterday(self) {
            return "Yesterday"
        }

        return formatted(.dateTime.day().month(.abbreviated))
    }
}

extension Array where Element: Identifiable {
    // The item above or below the item with this id, for the arrow keys of a list. Without that
    // item it gives the first item. At the end of the list it gives nil.
    func id(movingBy offset: Int, from id: Element.ID?) -> Element.ID? {
        guard let index = firstIndex(where: { $0.id == id }) else {
            return first?.id
        }

        return indices.contains(index + offset) ? self[index + offset].id : nil
    }
}

// The Delete key of a Mac gives U+007F. KeyEquivalent.delete is U+0008.
private let backspaceKey = KeyEquivalent("\u{7F}")

// A list on the left and the open item on the right, as in Mail. The list takes the focus with a
// click on a row. The arrow keys then open the item above or below, and the Delete key removes the
// open item when the screen gives remove. The focus is on the rows and not on the scroll view,
// because a focused scroll view uses the arrow keys to scroll.
struct ListDetailView<Item: Identifiable, Row: View, Detail: View>: View {
    let items: [Item]
    let openID: Item.ID?
    let listWidth: CGFloat
    let open: (Item.ID) -> Void
    let remove: (() -> Void)?
    let row: (Item, Bool) -> Row
    let detail: Detail
    @FocusState private var listHasFocus: Bool

    init(items: [Item], openID: Item.ID?, listWidth: CGFloat, open: @escaping (Item.ID) -> Void, remove: (() -> Void)? = nil, @ViewBuilder row: @escaping (Item, Bool) -> Row, @ViewBuilder detail: () -> Detail) {
        self.items = items
        self.openID = openID
        self.listWidth = listWidth
        self.open = open
        self.remove = remove
        self.row = row
        self.detail = detail()
    }

    private var keys: Set<KeyEquivalent> {
        remove == nil ? [.upArrow, .downArrow] : [.upArrow, .downArrow, .delete, .deleteForward, backspaceKey]
    }

    // The open item can come into the list after it opened, for example when a new filter loads.
    private var openItemIsListed: Bool {
        openID.map { id in items.contains { $0.id == id } } ?? false
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            row(item, item.id == openID)
                                .id(item.id)
                                .onTapGesture {
                                    listHasFocus = true
                                    open(item.id)
                                }

                            Divider()
                        }
                    }
                    .focusable(interactions: .edit)
                    .focused($listHasFocus)
                    .focusEffectDisabled()
                    .onKeyPress(keys: keys) { press in
                        handle(press.key)
                        return .handled
                    }
                }
                // The open item can be far down when the list appears, for example the mail of a
                // notification.
                .onChange(of: openID, initial: true) { _, id in
                    if let id {
                        reader.scrollTo(id)
                    }
                }
                .onChange(of: openItemIsListed) { _, listed in
                    if listed, let openID {
                        reader.scrollTo(openID)
                    }
                }
            }
            .frame(width: listWidth)

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func handle(_ key: KeyEquivalent) {
        switch key {
        case .upArrow, .downArrow:
            if let id = items.id(movingBy: key == .upArrow ? -1 : 1, from: openID) {
                open(id)
            }
        default:
            remove?()
        }
    }
}

// A key and its value in the head of an open item, such as the From line of a mail. A value with a
// link opens it in the browser. A value with an action is a link inside Nexus, with action help as
// its tooltip.
struct HeaderLine: View {
    let key: String
    let value: String
    var keyWidth: CGFloat = 40
    var truncation: Text.TruncationMode?
    var link: URL?
    var color: Color?
    var weight = Font.Weight.regular
    var action: (help: String, perform: () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .foregroundStyle(.secondary)
                .frame(width: keyWidth, alignment: .leading)

            if let link {
                Link(destination: link) {
                    valueText
                }
                .foregroundStyle(Color.accentText)
                .pointerStyle(.link)
                .help("Open \(value) in the browser")
            } else if let action {
                Button(action: action.perform) {
                    valueText
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentText)
                .pointerStyle(.link)
                .help(action.help)
            } else {
                valueText
                    .foregroundStyle(color ?? .primary)
                    .textSelection(.enabled)
            }
        }
        .font(.callout)
    }

    private var valueText: some View {
        Text(value)
            .fontWeight(weight)
            .lineLimit(truncation == nil ? nil : 1)
            .truncationMode(truncation ?? .tail)
    }
}

// A small tag in a list: the host of a site or a workspace, or a mark such as dd(). A workspace
// gets the branch icon. A mail or a request without a site gets "No site".
struct SiteTag: View {
    enum Tint {
        case accent
        case warning
        case error
        case neutral

        init(_ tone: DumpTagTone) {
            switch tone {
            case .accent: self = .accent
            case .warning: self = .warning
            case .error: self = .error
            case .neutral: self = .neutral
            }
        }

        var text: Color {
            switch self {
            case .accent: .accentText
            case .warning: .orangeText
            case .error: .redText
            case .neutral: .secondary
            }
        }

        var background: AnyShapeStyle {
            switch self {
            case .accent: AnyShapeStyle(Color.accentSoft)
            case .warning: AnyShapeStyle(Color.warningBackground)
            case .error: AnyShapeStyle(Color.errorBackground)
            case .neutral: AnyShapeStyle(.quaternary)
            }
        }
    }

    let text: String?
    var isWorkspace = false
    var tint = Tint.accent
    var monospaced = false
    // An icon before the text, for example the globe of a request of a public link.
    var systemImage: String?

    var body: some View {
        if let text {
            HStack(spacing: 3) {
                if let icon = systemImage ?? (isWorkspace ? "arrow.triangle.branch" : nil) {
                    Image(systemName: icon)
                        .imageScale(.small)
                }

                Text(text)
            }
            .font(.caption2.weight(monospaced ? .semibold : .medium))
            .monospaced(monospaced)
            .foregroundStyle(tint.text)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.background, in: .rect(cornerRadius: 4))
        } else {
            Text("No site")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

// The steps of a task with steps, for example a new site or the move from Herd. A running step
// whose title is waitsForUser waits for an action of the user. So it shows a hand and no spinner.
struct TaskStepList: View {
    let steps: [TaskStep]
    var waitsForUser: String?

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 10) {
                    icon(of: step)
                        .frame(width: 16)

                    Text(step.title)
                        .foregroundStyle(step.state == .waiting ? .secondary : .primary)
                        .lineLimit(1)

                    Spacer(minLength: 12)

                    if let value = value(of: step) {
                        Text(value)
                            .font(.callout)
                            .foregroundStyle(step.state == .failed ? Color.redText : .secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(height: 36)
                .padding(.horizontal, 12)

                if index < steps.count - 1 {
                    Divider()
                        .padding(.leading, 12)
                }
            }
        }
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }

    private func waits(_ step: TaskStep) -> Bool {
        step.state == .running && step.title == waitsForUser
    }

    @ViewBuilder
    private func icon(of step: TaskStep) -> some View {
        if waits(step) {
            Image(systemName: "hand.raised")
                .foregroundStyle(Color.accentText)
        } else {
            TaskStepIcon(state: step.state)
        }
    }

    private func value(of step: TaskStep) -> String? {
        switch step.state {
        case .running:
            waits(step) ? nil : step.detail
        case .done:
            step.seconds.map { "\($0) s" }
        case .failed:
            step.seconds.map { "Stopped after \($0) s" }
        case .waiting:
            nil
        }
    }
}

// The end of the log of a task with steps. It follows the newest line.
struct TaskLogBox: View {
    let lines: [String]
    var height: CGFloat = 160

    var body: some View {
        ScrollView {
            Text(lines.joined(separator: "\n"))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
        .defaultScrollAnchor(.bottom)
        .frame(height: height)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.separator)
        }
    }
}

// The icon of one step of a task with steps: a new site and the start of a public link.
struct TaskStepIcon: View {
    let state: TaskStepState

    var body: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.greenText)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(Color.redText)
        case .waiting:
            Image(systemName: "circle")
                .foregroundStyle(.tertiary)
        }
    }
}

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// The copy icon of a row. It is gray, as the remove icon of a row. The text comes from a closure,
// so it is made only on a click.
struct CopyButton: View {
    let help: String
    let text: () -> String

    var body: some View {
        Button {
            copyToPasteboard(text())
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

// A button in a sheet that installs a package that the sheet needs, for example "Install PHP 8.6".
// It shows "Installing…" while the download runs. It is off until the app knows the package.
struct PackageInstallButton: View {
    @Environment(AppModel.self) private var model

    let package: String
    let line: String
    let title: String

    var body: some View {
        let item = model.packages.first { $0.package == package && $0.line == line }
        let downloading = model.tasks.contains { task in
            if case .install(let name, let taskLine, _, _) = task.work {
                return name == package && taskLine == line
            }

            return false
        }

        Button(downloading ? "Installing…" : title) {
            if let item {
                model.install(item)
            }
        }
        .disabled(item == nil || downloading)
    }
}

extension View {
    // A screen title in the toolbar with a second line under it, as in the design.
    func screenTitle(_ title: String, subtitle: String) -> some View {
        navigationTitle(title)
            .navigationSubtitle(subtitle)
    }
}
