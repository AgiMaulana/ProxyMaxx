import Foundation

/// One `{"step":…,"state":…}` line, as `proxymaxx-cli android install` prints for agents.
public struct AndroidInstallStepEvent: Equatable, Sendable {
    public let step: String
    public let state: String

    public init(step: String, state: String) {
        self.step = step
        self.state = state
    }
}

/// Reads the installer's numbered lines into start/finish events.
///
/// Events follow the order the script actually runs the steps, which for `all` is
/// devices, certificate, proxy, tunnel, launch: the proxy is only pointed at the engine
/// once the certificate is in place, so a failed install never leaves a proxy behind.
public struct AndroidInstallStepTracker: Sendable {
    /// The step whose numbered line was seen last and has not been closed yet.
    private var open: Int?
    /// The script prints `✅ Done` twice when it shows both the plain and tunnel messages.
    /// Finishing is one step, so it is reported once.
    private var finished = false
    /// True once the script printed any `❌` line.
    public private(set) var isFailed = false

    public init() {}

    /// Events caused by one new log line. Empty when the line says nothing about a step.
    ///
    /// The line is matched untrimmed on purpose: recovery advice prints indented numbered
    /// lists, and trimming would turn `"   1. Restart your app"` into phase 1.
    public mutating func consume(_ line: String) -> [AndroidInstallStepEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("❌") {
            isFailed = true
            return close(state: "failed")
        }
        if AndroidInstallProgress.isDone(line) {
            var events = close(state: "done")
            guard !finished else { return events }
            finished = true
            let finishing = AndroidInstallProgress.title(for: AndroidInstallProgress.total)
            events.append(AndroidInstallStepEvent(step: finishing, state: "running"))
            events.append(AndroidInstallStepEvent(step: finishing, state: "done"))
            return events
        }
        guard let number = AndroidInstallProgress.phaseNumber(in: line), number != open else {
            return []
        }
        var events = close(state: "done")
        open = number
        events.append(AndroidInstallStepEvent(step: AndroidInstallProgress.title(for: number), state: "running"))
        return events
    }

    private mutating func close(state: String) -> [AndroidInstallStepEvent] {
        guard let open else { return [] }
        self.open = nil
        return [AndroidInstallStepEvent(step: AndroidInstallProgress.title(for: open), state: state)]
    }
}
