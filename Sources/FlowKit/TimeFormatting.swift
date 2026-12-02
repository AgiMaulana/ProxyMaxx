import Foundation

/// Wall-clock rendering of capture timestamps.
public enum TimeFormatting {
    /// Local time a flow started, to the millisecond: `14:03:27.418`.
    ///
    /// One fixed format so the traffic list and the inspector agree on how a captured
    /// moment reads.
    public static func clockTime(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}
