import Foundation

// The words for a restore point that the app, the nexus command and the agents share. All texts of
// Nexus are in English, so the dates are too.
public enum RestorePointText {
    // The start of two messages of nexusd. The sheet has a button for each of them.
    public static let notEnoughSpace = "There is not enough disk space."
    public static let damagedFile = "The file of this restore point is damaged or gone."
    // After an error in the file of a large database.
    public static let triesAgain = "Nexus still has the data and tries again within an hour."

    // "Today at 14:02", "Yesterday at 16:45" or "12 December at 09:00".
    public static func saved(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        "\(day(date, now: now, calendar: calendar)) at \(time(date, calendar: calendar))"
    }

    // In the middle of a sentence: "today at 14:02".
    public static func savedInSentence(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let text = saved(date, now: now, calendar: calendar)
        return text.hasPrefix("Today") || text.hasPrefix("Yesterday") ? text.prefix(1).lowercased() + text.dropFirst() : text
    }

    // The column of a list in the terminal: "Today 14:02".
    public static func savedShort(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        "\(day(date, now: now, calendar: calendar)) \(time(date, calendar: calendar))"
    }

    // "30 December", also for a day of the next year, because a point stays for some days.
    public static func dayAndMonth(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(style(calendar).day().month(.wide))
    }

    // "kept until 30 December" or "kept until you remove it".
    public static func kept(_ point: RestorePoint, calendar: Calendar = .current) -> String {
        "kept until \(point.keptUntil.map { dayAndMonth($0, calendar: calendar) } ?? "you remove it")"
    }

    // The line below the name in the sheet: "Yesterday at 11:20 · by Claude Code · kept until 29 December".
    public static func details(_ point: RestorePoint, now: Date = .now, calendar: Calendar = .current) -> String {
        var parts = [saved(point.saved, now: now, calendar: calendar)]

        if case .agent(let name) = point.reason {
            parts.append("by \(name)")
        }

        return (parts + [kept(point, calendar: calendar)]).joined(separator: " · ")
    }

    // What going back does, before the question.
    public static func question(_ point: RestorePoint, now: Date = .now, calendar: Calendar = .current) -> String {
        "\(point.target.displayName) gets the data of \(savedInSentence(point.saved, now: now, calendar: calendar)) again."
    }

    public static func wentBack(_ point: RestorePoint, undo: RestorePoint?, now: Date = .now, calendar: Calendar = .current) -> String {
        let done = "\(point.target.displayName) has the data of \(savedInSentence(point.saved, now: now, calendar: calendar)) again."
        return undo.map { "\(done) To undo this, go back to \"\($0.name)\"." } ?? done
    }

    // shop-2026-12-24.sql.gz. The name of a file of SQLite already has an extension.
    public static func exportName(_ target: RestorePointTarget, format: ExportFormat, date: Date = .now, calendar: Calendar = .current) -> String {
        var name = target.displayName

        if case .file = target {
            name = (name as NSString).deletingPathExtension
        }

        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(name)-\(String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)).\(format.fileExtension)"
    }

    private static func day(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today"
        }

        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }

        return dayAndMonth(date, calendar: calendar)
    }

    private static func time(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private static func style(_ calendar: Calendar) -> Date.FormatStyle {
        Date.FormatStyle(locale: Locale(identifier: "en_GB"), calendar: calendar, timeZone: calendar.timeZone)
    }
}
