import AppKit
import Observation
import Sparkle

// Without its Dock icon Nexus is an app of the menu bar only. Sparkle then opens the window of a
// scheduled update behind the windows of the other apps, and the user does not see that window.
// So in that case Nexus shows the update itself: the menu bar icon gets a mark, and the panel
// names the update (design "Menu Bar Panel · Update available"). Its button brings the window of
// Sparkle to the front. With its Dock icon Nexus keeps the standard behavior of Sparkle. These are
// the "gentle reminders" of Sparkle: https://sparkle-project.org/documentation/gentle-reminders
// Sparkle calls these methods on the main thread.
@Observable
final class UpdateReminder: NSObject, SPUStandardUserDriverDelegate {
    // The version of the update that waits for the user.
    private(set) var version: String?

    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    // In immediate focus, for example soon after a launch, Sparkle brings its window to the front
    // itself.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus || NSApplication.shared.activationPolicy() == .regular
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !handleShowingUpdate else {
            return
        }

        version = update.displayVersionString
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        version = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        version = nil
    }

    #if DEBUG
    // A Debug build does not start the updater. So the launch argument --update-reminder <version>
    // shows the reminder for a check of the design.
    func preview(version: String) {
        self.version = version
    }

    func endPreview() {
        version = nil
    }
    #endif
}
