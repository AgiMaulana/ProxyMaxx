import Foundation

/// Wall-clock rendering of capture timestamps.
public enum TimeFormatting {
    /// The moment a flow started, spelled out: `2 Dec 2026 14:03:27`.
    ///
    /// One fixed format so the traffic list and the inspector agree on how a captured
    /// moment reads. Fixed rather than locale-driven so a captured date keeps its digits
    /// when a log or a screenshot is read on another machine.
    public static func humanReadable(_ date: Date) -> String {
        timestampFormatter.string(from: date)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM yyyy HH:mm:ss"
        return formatter
    }()
}
