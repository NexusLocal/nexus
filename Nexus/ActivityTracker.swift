import AppKit
import NexusCore

// Writes what the user does to the activity log, so a problem can be traced later (owner). It uses
// the name of a control and of a window. It never reads a value or a key press, so typed text and
// passwords stay out of the log.
enum ActivityTracker {
    nonisolated static let log = ActivityLog(file: NexusPaths.standard.activityLog, source: "app")

    private static let textRoles: Set<NSAccessibility.Role> = [.staticText, .textField, .textArea]
    private static var clickMonitor: Any?

    static func start() {
        log.write("launch", "Nexus \(NexusVersion.current()) build \(NexusVersion.build()), \(ProcessInfo.processInfo.operatingSystemVersionString)")

        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            logClick(event)
            return event
        }

        let center = NotificationCenter.default

        // The queue is the main queue. So the menu item is safe to read on the main actor, although
        // the compiler cannot see that.
        center.addObserver(forName: NSMenu.didSendActionNotification, object: nil, queue: .main) { notification in
            nonisolated(unsafe) let item = notification.userInfo?["MenuItem"] as? NSMenuItem

            MainActor.assumeIsolated {
                if let item {
                    log.write("menu", item.title)
                }
            }
        }

        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { notification in
            let window = notification.object as? NSWindow

            MainActor.assumeIsolated {
                if let window {
                    log.write("window", windowName(window))
                }
            }
        }

        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            log.write("stop", "Nexus quits")
            log.waitForWrites()
        }
    }

    // Another app, such as a window switcher, can send a mouse-down far outside a window to bring
    // that window to the front. That is no click, and the line of the window shows the change.
    private static func logClick(_ event: NSEvent) {
        let window = event.window

        if let window, !NSRect(origin: .zero, size: window.frame.size).contains(event.locationInWindow) {
            return
        }

        let point = window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? NSEvent.mouseLocation
        let place = "the point \(Int(event.locationInWindow.x)), \(Int(event.locationInWindow.y))"
        let windowPlace = window.map { "in window \"\(windowName($0))\"" } ?? "outside the windows of Nexus"

        log.write("click", "\(nameOfClickedControl(at: point) ?? place) \(windowPlace)")
    }

    // A sheet has no title of its own. Its parent window tells where it is.
    private static func windowName(_ window: NSWindow) -> String {
        if !window.title.isEmpty {
            return window.title
        }

        if let parent = window.sheetParent, !parent.title.isEmpty {
            return "A sheet of \(parent.title)"
        }

        return "A window without a title"
    }

    // SwiftUI often gives the name to a parent of the element under the pointer.
    private static func nameOfClickedControl(at point: NSPoint) -> String? {
        var element = NSApplication.shared.accessibilityHitTest(point) as? any NSAccessibilityProtocol

        for _ in 0..<4 {
            guard let current = element, current.accessibilityRole() != .window else {
                return nil
            }

            if let name = controlName(of: current) {
                return name
            }

            element = current.accessibilityParent() as? any NSAccessibilityProtocol
        }

        return nil
    }

    private static func controlName(of element: any NSAccessibilityProtocol) -> String? {
        // The name of a text can be its content, such as a value of a .env file.
        if let role = element.accessibilityRole(), textRoles.contains(role) {
            return nil
        }

        let name = [element.accessibilityLabel(), element.accessibilityTitle()].compactMap { $0 }.first { !$0.isEmpty }
        return name.map { "\"\($0)\"" }
    }
}
