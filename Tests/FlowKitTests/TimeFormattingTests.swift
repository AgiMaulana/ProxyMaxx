import XCTest
@testable import FlowKit

final class TimeFormattingTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        return calendar
    }()

    /// Parse `2026-12-02 22:57:59` in the current zone.
    private func date(_ text: String) -> Date {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone.current
        parser.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return parser.date(from: text)!
    }

    func testTodayRendersTheDayNameAndTheTime() {
        let now = date("2026-12-02 23:30:00")
        XCTAssertEqual(
            TimeFormatting.humanReadable(date("2026-12-02 09:05:07"), now: now, calendar: calendar),
            "Today, 09:05:07"
        )
    }

    func testYesterdayRendersTheDayNameAndTheTime() {
        let now = date("2026-12-02 00:30:00")
        XCTAssertEqual(
            TimeFormatting.humanReadable(date("2026-12-01 22:57:59"), now: now, calendar: calendar),
            "Yesterday, 22:57:59"
        )
    }

    func testOlderRendersTheFullDate() {
        let now = date("2026-12-04 08:00:00")
        XCTAssertEqual(
            TimeFormatting.humanReadable(date("2026-12-02 22:57:59"), now: now, calendar: calendar),
            "2 Dec 2026 22:57:59"
        )
    }
}
