import XCTest
@testable import FlowKit

final class TimeFormattingTests: XCTestCase {
    func testHumanReadableRendersADateAndATime() {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 2
        components.hour = 9
        components.minute = 5
        components.second = 7
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let date = calendar.date(from: components)!

        XCTAssertEqual(TimeFormatting.humanReadable(date), "2 Dec 2026 09:05:07")
    }
}
