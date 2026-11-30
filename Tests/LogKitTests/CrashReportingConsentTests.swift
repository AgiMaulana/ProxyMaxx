import XCTest
@testable import LogKit

final class CrashReportingConsentTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        suite = "CrashReportingConsentTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
    }

    /// The regression this suite exists for: a launch in a build with no endpoint used to
    /// clear consent and the "asked" answer. A DSN-less bundle sharing the app's defaults
    /// (a stale copy with the same identifier) must not undo what the user chose.
    func testUnavailableBuildLeavesStoredConsentAlone() {
        CrashReportingConsent.setEnabled(true, in: defaults)
        XCTAssertFalse(
            CrashReportingConsent.shouldStartReporting(isAvailable: false, in: defaults),
            "A build that cannot report must not start the SDK"
        )
        XCTAssertTrue(
            CrashReportingConsent.isEnabled(in: defaults),
            "An inability to report must not clear the stored consent"
        )
        XCTAssertTrue(
            CrashReportingConsent.wasAsked(in: defaults),
            "An inability to report must not reopen the prompt"
        )
    }

    func testAvailableBuildStartsOnlyWithConsent() {
        XCTAssertFalse(CrashReportingConsent.shouldStartReporting(isAvailable: true, in: defaults))

        CrashReportingConsent.setEnabled(true, in: defaults)
        XCTAssertTrue(CrashReportingConsent.shouldStartReporting(isAvailable: true, in: defaults))
    }
}
