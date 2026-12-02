import Foundation

/// Wall-clock rendering of capture timestamps.
public enum TimeFormatting {
    /// The moment a flow started, spelled out.
    ///
    /// Today and yesterday name the day — `Today, 22:57:59` — because that is how a reader
    /// thinks about traffic just captured; anything older carries the date, `2 Dec 2026 22:57:59`.
    /// Fixed rather than locale-driven so a captured date keeps its digits when a log or a
    /// screenshot is read on another machine.
    public static func humanReadable(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today, \(timeFormatter.string(from: date))"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(timeFormatter.string(from: date))"
        }
        return timestampFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM yyyy HH:mm:ss"
        return formatter
    }()
}
