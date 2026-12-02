import XCTest
@testable import FlowKit

final class TimeFormattingTests: XCTestCase {
    func testClockTimeRendersLocalWallClockToTheMillisecond() {
        var components = DateComponents()
        components.year = 2026
        components.month = 3
        components.day = 14
        components.hour = 9
        components.minute = 5
        components.second = 7
        components.nanosecond = 123_000_000
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let date = calendar.date(from: components)!

        XCTAssertEqual(TimeFormatting.clockTime(date), "09:05:07.123")
    }
}
