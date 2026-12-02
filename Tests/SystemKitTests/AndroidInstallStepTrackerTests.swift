import XCTest
@testable import SystemKit

/// `android install` prints one NDJSON step object per transition. The mapping from the
/// installer's numbered lines to those objects is what an agent follows, so these pin the
/// order the script actually runs in and the failure/rename edges.
final class AndroidInstallStepTrackerTests: XCTestCase {
    private func events(_ lines: [String]) -> [AndroidInstallStepEvent] {
        var tracker = AndroidInstallStepTracker()
        return lines.flatMap { tracker.consume($0) }
    }

    /// The `all` mode installs the certificate before it points the proxy: a consent
    /// failure must leave the device untouched, so the proxy step cannot come second.
    func testInstallOrderFollowsTheScript() {
        let events = events([
            "1. Checking for devices...",
            "✅ Found: emulator-5554",
            "",
            "3. Installing the ProxyMaxx certificate as a system CA…",
            "✅ Certificate installed into the system store",
            "2. Setting the HTTP proxy to 10.0.2.2:9090…",
            "✅ Proxy set",
            "4. Installing the ProxyMaxx tunnel app…",
            "✅ Tunnel app installed",
            "5. Launching the tunnel app…",
            "✅ Launched",
            "✅ Done"
        ])

        XCTAssertEqual(events, [
            .init(step: "Checking for devices", state: "running"),
            .init(step: "Checking for devices", state: "done"),
            .init(step: "Installing the certificate", state: "running"),
            .init(step: "Installing the certificate", state: "done"),
            .init(step: "Setting the proxy", state: "running"),
            .init(step: "Setting the proxy", state: "done"),
            .init(step: "Installing the tunnel app", state: "running"),
            .init(step: "Installing the tunnel app", state: "done"),
            .init(step: "Launching the tunnel app", state: "running"),
            .init(step: "Launching the tunnel app", state: "done"),
            .init(step: "Finishing", state: "running"),
            .init(step: "Finishing", state: "done")
        ])
    }

    /// The same numbered line repeated as the tail re-reads is one step, not two.
    func testRepeatedLineDoesNotRestartTheStep() {
        let events = events(["3. Installing the certificate", "3. Installing the certificate"])
        XCTAssertEqual(events, [.init(step: "Installing the certificate", state: "running")])
    }

    /// A `❌` closes the running step as failed and nothing after it should reopen it.
    func testFailureClosesTheRunningStep() {
        let events = events([
            "3. Installing the certificate",
            "❌ adb root is unavailable on emulator-5554."
        ])
        XCTAssertEqual(events, [
            .init(step: "Installing the certificate", state: "running"),
            .init(step: "Installing the certificate", state: "failed")
        ])
    }

    /// The script prints `✅ Done` from both success messages; Finishing is reported once.
    func testDoubleDoneReportsFinishingOnce() {
        let events = events(["4. Installing the tunnel app", "✅ Done", "✅ Done"])
        XCTAssertEqual(events, [
            .init(step: "Installing the tunnel app", state: "running"),
            .init(step: "Installing the tunnel app", state: "done"),
            .init(step: "Finishing", state: "running"),
            .init(step: "Finishing", state: "done")
        ])
    }

    /// Recovery advice is indented; those numbers are not progress.
    func testIndentedAdviceIsNotAStep() {
        let events = events([
            "❌ No device or emulator is connected.",
            "       1) Android Studio → Tools → Device Manager",
            "   2) Start an emulator and wait for it to finish booting"
        ])
        // No numbered line ran first, so there is no step to close.
        XCTAssertEqual(events, [])
    }
}
