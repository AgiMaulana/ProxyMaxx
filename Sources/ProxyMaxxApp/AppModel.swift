import Foundation
import Darwin
import AppKit
import SwiftUI
import Combine
import FlowKit
import ProxyKit
import CertKit
import RuleKit
import SystemKit
import ClientKit
import LogKit
import SentryKit
import Branding

/// Coordinates the proxy engine, the flow store, the rule store and the system-level
/// integrations. Everything the UI observes lives here.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published var port: Int = 9090 {
        didSet {
            guard port != oldValue else { return }
            UserDefaults.standard.set(port, forKey: Self.portDefaultsKey)
        }
    }
    /// Port for the SOCKS5 listener. Android devices reach the proxy through SOCKS5, since
    /// the system proxy never sees traffic from apps that ignore it.
    @Published var socksPort: Int = 8989 {
        didSet {
            guard socksPort != oldValue else { return }
            UserDefaults.standard.set(socksPort, forKey: Self.socksPortDefaultsKey)
        }
    }
    /// The port SOCKS5 actually bound, which differs if the requested one was already taken.
    @Published private(set) var boundSocksPort: Int?
    /// An upstream SOCKS5 hop every origin dial is tunnelled through. Empty host means
    /// dial origins directly. The engine is built with the value at start.
    @Published var upstreamSOCKSHost: String = "" {
        didSet {
            guard upstreamSOCKSHost != oldValue else { return }
            UserDefaults.standard.set(upstreamSOCKSHost, forKey: Self.upstreamSOCKSDefaultsKey)
        }
    }
    @Published var upstreamSOCKSPort: Int = 1080 {
        didSet {
            guard upstreamSOCKSPort != oldValue else { return }
            UserDefaults.standard.set(upstreamSOCKSPort, forKey: Self.upstreamSOCKSPortDefaultsKey)
        }
    }

    /// The hop the engine should use, or nil when the host field is empty.
    var upstreamSOCKS: UpstreamSOCKS5? {
        let host = upstreamSOCKSHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, (1...65535).contains(upstreamSOCKSPort) else { return nil }
        return UpstreamSOCKS5(host: host, port: upstreamSOCKSPort)
    }
    @Published private(set) var systemProxyEnabled = false
    @Published private(set) var certificateInstalled = false
    /// The Certificate sheet is a property of the model, not of one window's `@State`, so
    /// the Settings window can open it on the main window, the same way it opens the
    /// Android guides.
    @Published var showCertificateSheet = false

    /// Re-read the user trust settings for the root certificate.
    ///
    /// Trust lives in the keychain, not in this process: it can have been granted or
    /// withdrawn from Keychain Access, from a script, or by an install that outlived a
    /// crash. The Certificate sheet calls this so what it shows is the current state.
    func refreshCertificateTrust() {
        certificateInstalled = CertificateTrust.isInstalled(commonName: certificateCommonName)
        if certificateInstalled {
            // The request that was refused is no longer refused for this reason.
            trustCertificateRequired = false
        }
    }

    /// Put the CA's common name on screen before the proxy has started.
    ///
    /// The name is normally read when the engine starts, so a user who opens Settings or the
    /// Certificate sheet first would see the blank field. The CA file exists on disk from the
    /// first run whether or not the engine is up, so read it from there.
    func loadCertificateNameIfNeeded() {
        guard certificateCommonName.isEmpty, let authority = try? CertificateStorage.loadOrCreate() else { return }
        certificateCommonName = authority.commonName
    }

    /// Set when a System Proxy request was refused for want of a trusted root certificate.
    /// The window turns this into a banner that names the cause and opens the Certificates
    /// pane, so the refusal leads somewhere instead of ending in an alert.
    @Published private(set) var trustCertificateRequired = false
    /// True when the system proxy still points here from a run that did not exit cleanly.
    @Published private(set) var staleSystemProxy = false
    /// Confirm certificate changes with Touch ID. Optional: no authorization is actually
    /// required for the user trust domain, so this is an extra confirmation, not a gate.
    @Published var useTouchIDForCertificates: Bool = false {
        didSet {
            guard useTouchIDForCertificates != oldValue else { return }
            UserDefaults.standard.set(useTouchIDForCertificates, forKey: Self.touchIDDefaultsKey)
        }
    }
    /// Decode intercepted HTTP/2 into per-stream flows. Default on since the Phase 5
    /// rollout (#84); the engine is built with the value at start, so a change takes
    /// effect on the next proxy start, like the port fields do.
    @Published var http2DecodingEnabled: Bool = true {
        didSet {
            guard http2DecodingEnabled != oldValue else { return }
            UserDefaults.standard.set(http2DecodingEnabled, forKey: Self.http2DecodingDefaultsKey)
        }
    }
    /// Serve HTTP/2 to clients that connect to the listener speaking the h2c
    /// prior-knowledge preface (#98). Off by default — no client is known to refuse
    /// HTTP/1.1 toward proxies — and the engine is built with the value at start.
    @Published var http2ClientLegEnabled: Bool = false {
        didSet {
            guard http2ClientLegEnabled != oldValue else { return }
            UserDefaults.standard.set(http2ClientLegEnabled, forKey: Self.http2ClientLegDefaultsKey)
        }
    }
    @Published var certificateCommonName: String = "ProxyMaxx Root CA"
    @Published var lastError: String?
    @Published var activityLog: [String] = []

    /// Handoff buffer coalescing snapshots off the main actor before batch drain.
    let ingestBuffer = FlowIngestBuffer()

    /// Periodic drain task running every 100 ms on the main actor.
    private var ingestDrainTask: Task<Void, Never>?

    /// Lock protecting control events (state changes, diagnostics) from arbitrary threads.
    private let controlLock = NSLock()
    private var pendingDiagnostics: [String] = []
    private var pendingStateChange: (running: Bool, port: Int)?

    // MARK: - Remote diagnostics

    /// Remote crash reporting. The concrete Sentry implementation lives behind this
    /// protocol so the rest of the app never imports the SDK.
    let crashReporting: CrashReportingService
    /// Off unless the user turned it on. Changing it both persists consent and
    /// starts or stops the SDK, so there is no state where the UI and SDK disagree.
    @Published var errorReportingEnabled: Bool = false {
        didSet {
            guard errorReportingEnabled != oldValue else { return }
            CrashReportingConsent.setEnabled(errorReportingEnabled)
            if errorReportingEnabled {
                crashReporting.enable()
            } else {
                crashReporting.disable()
            }
        }
    }
    var isCrashReportingAvailable: Bool { crashReporting.isAvailable }
    /// Drives the bottom-right prompt. Raised once per launch while the choice is open,
    /// never in a launch where the user already answered or turned reporting on.
    @Published var showErrorReportingPrompt = false
    /// True when error reporting is off because the user already answered "Don't ask
    /// again" (or "Not now" in an earlier launch), so Settings can say why nothing is
    /// being asked. Kept as observable state because `UserDefaults` is not.
    @Published private(set) var errorReportingDeclinedAtLaunch = false

    /// Offers error reporting if this launch should ask. Called once the window is on
    /// screen, so the prompt lands on a visible window rather than beside a blank one.
    func presentErrorReportingPromptIfNeeded() {
        guard isCrashReportingAvailable, CrashReportingConsent.isPromptDue() else { return }
        showErrorReportingPrompt = true
    }

    /// "Enable": consent, the SDK, and the Settings switch all move together.
    func acceptErrorReportingPrompt() {
        CrashReportingConsent.setAsked()
        errorReportingDeclinedAtLaunch = false
        errorReportingEnabled = true
        showErrorReportingPrompt = false
    }

    /// "Not now": the switch stays off for this launch but the prompt is still owed on a
    /// later one, so a missed click is not a permanent decision.
    func dismissErrorReportingPrompt() {
        showErrorReportingPrompt = false
    }

    /// "Don't ask again": off, and no further prompts until the user changes Settings.
    func declineErrorReportingPrompt() {
        CrashReportingConsent.setAsked()
        errorReportingDeclinedAtLaunch = true
        showErrorReportingPrompt = false
    }

    // MARK: - Updates

    /// The newest release GitHub reports, once a check has succeeded.
    @Published private(set) var availableUpdate: LatestRelease?
    /// The version the executed copy reports, or nil for an unbundled build. Nil means the
    /// app never claims an update: `swift run` is not an installation.
    @Published private(set) var installedVersion: ReleaseVersion?
    /// Which upgrade the origin allows. Decided once, at launch, because it depends only on
    /// where the bundle sits.
    @Published private(set) var installOrigin: InstallOrigin = .development
    /// Drives the bottom-right balloon. Raised at most once per launch, and only for a
    /// release newer than both this copy and the last version the user silenced.
    @Published var showUpdatePrompt = false
    @Published private(set) var updateCheckInFlight = false
    /// A manual check from Settings shows its outcome even when there is nothing to install.
    @Published private(set) var updateCheckMessage: String?
    /// Non-nil while `brew upgrade` runs, so the balloon can show progress instead of
    /// offering the button twice.
    @Published private(set) var updateUpgradeInFlight = false
    /// True once `brew upgrade` succeeded during this session, so the balloon can offer a
    /// one-click relaunch into the newly installed bundle.
    @Published private(set) var updateUpgradeSucceeded = false
    /// What went wrong with the last upgrade attempt. Shown in the balloon, next to the
    /// command the user can copy instead.
    @Published private(set) var updateUpgradeFailure: String?

    private let updateChecker = GitHubUpdateChecker()
    private var updateTask: Task<Void, Never>?

    /// The command the balloon offers to copy. Depends on how this copy was installed: an
    /// install the cask owns upgrades, anything else is told how to move onto the cask.
    var updateCommand: String { UpdatePlan.homebrewCommand(for: installOrigin) }

    /// True when "Upgrade Now" is a real option rather than a command to copy.
    var canRunUpdate: Bool {
        installOrigin == .homebrew && availableUpdate != nil && !updateUpgradeInFlight && !updateUpgradeSucceeded
    }

    /// Decides the install origin once, then asks GitHub when a check is due: the first
    /// ever check waits for its daily window, and once an ETag is known every launch
    /// revalidates for free (see `UpdateCheckState.isCheckDue`). The request is what makes
    /// macOS ask for network access on a fresh install, so it happens while the window is
    /// on screen rather than on the user's first captured flow.
    func checkForUpdatesIfNeeded() {
        installOrigin = InstallOriginDetector.origin(bundleURL: Bundle.main.bundleURL)
        #if DEBUG
        // `PROXYMAXX_UPDATE_SMOKE_TEST=1 Scripts/run.sh debug` pretends to be the cask
        // install of an old release, so the balloon can be walked through end to end. Debug
        // only: a release build has no path that skips the version gate.
        // Both lines sit inside `#if DEBUG`, so a release build never reads the variable.
        let smokeTest = UpdateCheckState.isSmokeTest
        if smokeTest { installOrigin = .homebrew }
        #else
        let smokeTest = false
        #endif
        // A checkout or `swift run` has no released version to be behind.
        guard let installed = smokeTest
                ? ReleaseVersion("0.1.0")!
                : InstalledVersion.comparableVersion() else {
            installedVersion = nil
            return
        }
        installedVersion = installed
        guard smokeTest || UpdateCheckState.isCheckDue() else { return }
        runUpdateCheck(manual: false)
    }

    /// The Settings button. Ignores the daily window but keeps a small cooldown, so a double
    /// click cannot spend two of GitHub's 60 hourly requests.
    func checkForUpdatesManually() {
        guard !updateCheckInFlight else { return }
        guard UpdateCheckState.isManualCheckAllowed() else {
            updateCheckMessage = L10n.string("update.check.cooldown")
            return
        }
        runUpdateCheck(manual: true)
    }

    /// Hides the balloon for this release only. A later release is offered again.
    func dismissUpdatePrompt() {
        if let release = availableUpdate {
            UpdateCheckState.dismiss(version: release.version)
        }
        showUpdatePrompt = false
    }

    /// Opens the release page. Used both by the balloon's secondary action and by the
    /// Settings card, and it is the only path that leaves the app for an update.
    func openReleasePage() {
        guard let release = availableUpdate else { return }
        NSWorkspace.shared.open(release.pageURL)
    }

    /// Runs the upgrade through Homebrew and reports what happened. On success the running
    /// process is the old binary, so the balloon tells the user to relaunch rather than
    /// pretending this copy changed.
    func runUpdateUpgrade() {
        guard canRunUpdate else { return }
        updateUpgradeInFlight = true
        updateUpgradeFailure = nil
        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                HomebrewUpgrader.upgrade()
            }.value
            guard let self else { return }
            updateUpgradeInFlight = false
            if outcome.succeeded {
                updateUpgradeSucceeded = true
                updateCheckMessage = L10n.string("update.upgrade.succeeded")
                // The installed copy is now the new release: a relaunch is all that is left.
                availableUpdate = nil
                UpdateCheckState.recordCheck()
            } else {
                updateUpgradeFailure = outcome.output.isEmpty
                    ? L10n.string("update.upgrade.failed")
                    : outcome.output
            }
        }
    }

    /// Quits this process and reopens the newly installed app bundle once this PID exits.
    func relaunchUpdatedApp() {
        let bundleURL: URL = {
            let current = Bundle.main.bundleURL
            if current.pathExtension == "app" {
                return current
            }
            return URL(fileURLWithPath: InstallOriginDetector.applicationsDirectory)
                .appendingPathComponent(InstallOriginDetector.appBundleName)
        }()
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            #"while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; open "$2""#,
            "--",
            "\(pid)",
            bundleURL.path,
        ]
        try? process.run()
        NSApplication.shared.terminate(nil)
    }

    private func runUpdateCheck(manual: Bool) {
        guard let installed = installedVersion else { return }
        updateCheckInFlight = true
        if manual { updateCheckMessage = nil }
        updateTask?.cancel()
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { updateCheckInFlight = false }
            do {
                let release = try await updateChecker.fetchLatestRelease()
                guard !Task.isCancelled else { return }
                UpdateCheckState.recordCheck()
                if UpdateCheckState.shouldOffer(release, installed: installed) {
                    availableUpdate = release
                    updateCheckMessage = manual
                        ? L10n.format("update.check.available", release.version.description)
                        : nil
                    // A check from the menu has no message row to land in: the balloon is
                    // the visible answer, for that entry point and Settings alike.
                    showUpdatePrompt = true
                } else {
                    availableUpdate = nil
                    if manual {
                        updateCheckMessage = L10n.format("update.check.current", installed.description)
                    }
                }
            } catch {
                // A failed check is not a user-facing problem: the balloon simply stays
                // down, and the next launch's window tries again.
                if manual {
                    updateCheckMessage = L10n.string("update.check.failed")
                }
            }
        }
    }

    // MARK: - Android

    /// Which route the Android setup takes. See `AndroidInstallMode`.
    @Published var androidMode: AndroidInstallMode = .auto
    /// Whether to touch real devices as well as emulators. Off by default: the certificate
    /// install is destructive to the device's trust store.
    @Published var androidIncludePhysical = false
    @Published var androidSerial: String?
    @Published private(set) var androidDevices: [AndroidDevice] = []
    /// Devices whose emulator is still running, as the traffic sidebar lists them. Refreshed
    /// while the proxy runs so an emulator that starts or stops shows up without a click.
    @Published private(set) var connectedDevices: [AndroidDevice] = []
    private var deviceMonitorTask: Task<Void, Never>?
    /// Peer addresses already resolved to a device, so a busy device does not spawn one
    /// `adb` call per connection. Cleared whenever the device list changes.
    nonisolated(unsafe) private static var deviceByAddress: [String: ConnectedDevice] = [:]
    nonisolated private static let deviceCacheLock = NSLock()
    @Published private(set) var androidBusy = false
    @Published private(set) var androidLog: [String] = []
    /// True once a run in this session completed without failing. Not persisted: the device
    /// side can change without this app knowing, so the guide never claims it across launches.
    @Published private(set) var androidFinished = false
    /// Whether the output panel is open. It opens when Install or Revert is pressed and stays
    /// open afterwards, because at that point its lines are the report; the user can close it.
    @Published var androidShowsOutput = false
    /// The serials of listed devices whose emulator is actually alive. `adb devices` keeps
    /// reporting an emulator after it has been closed.
    @Published private(set) var androidRunningSerials: Set<String> = []
    /// Whether the selected device's ADB shell is already root, read when the guide opens and
    /// after each run. Read-only; the guide uses it to say "Rooted" rather than guess.
    @Published private(set) var androidRooted = false
    /// Whether the selected device's **system** trust store still holds the ProxyMaxx CA.
    ///
    /// Nil while unknown, or when the probe could not run. False is the reboot case: the
    /// installer's system store is a tmpfs, so the CA is gone while the device, and a tunnel
    /// that reconnects after the reboot, are not. Intercepting then fails every TLS handshake
    /// with "Trust anchor for certification path not found", which reads as no internet.
    @Published private(set) var androidSystemCertificateInstalled: Bool?
    /// Whether the tunnel app is installed on the selected device. Its presence is what makes
    /// the reboot warning meaningful: a device that was never set up has no missing CA to fix.
    @Published private(set) var androidTunnelInstalled: Bool?
    /// The last Android setup failure. Shown inside the guide, not as an app alert: the
    /// guide is a sheet, so an alert attached to the main window would only appear after
    /// the sheet closes, which reads as the click having done nothing.
    @Published private(set) var androidError: String?
    /// Consent for the Play Store AVD route. Recorded explicitly because it is the one part
    /// of this feature that grants root on the emulator.
    @Published var androidEnableMagisk: Bool = true {
        didSet {
            guard androidEnableMagisk != oldValue else { return }
            UserDefaults.standard.set(androidEnableMagisk, forKey: Self.androidMagiskDefaultsKey)
        }
    }
    /// Serials already offered an automatic certificate repair this session, so a device that
    /// cannot be repaired is not retried on every refresh.
    private var androidAutoRepairedSerials: Set<String> = []
    private var androidStreamTask: Task<Void, Never>?
    private var androidProbeTask: Task<Void, Never>?
    /// The two guide windows. Held here so the menu and the toolbar can both open them.
    @Published var showAndroidEmulatorGuide = false
    @Published var showAndroidDeviceGuide = false
    /// The Map Local window. Held here so both the menu and the toolbar can open it.
    @Published var showMapLocalWindow = false
    @Published var showBlockListWindow = false
    @Published var showMapRemoteWindow = false
    /// The Reverse Proxy window: local listeners forwarding to fixed upstreams.
    @Published var showInletWindow = false
    /// The DNS Spoofing window. Held here so both the menu and the toolbar can open it.
    @Published var showDnsWindow = false
    /// The Network Throttling window: per-URL rate and latency simulation.
    @Published var showThrottlingWindow = false
    /// The Scripting window: JavaScript rules over matched requests and responses.
    @Published var showScriptingWindow = false
    @Published var showWebSocketWindow = false
    /// The Breakpoint window: held exchanges and breakpoint rules.
    @Published var showBreakpointWindow = false
    /// Exchanges currently paused at a breakpoint rule.
    @Published private(set) var pendingBreakpoints: [BreakpointPauseSnapshot] = []
    /// The Diff window, with the flow the table handed over as its left side.
    @Published var showDiffWindow = false
    @Published var diffSeed: Flow?
    /// The Compose window, optionally seeded from a capture.
    @Published var showComposeWindow = false
    @Published var composeSeed: Flow?

    let flowStore = FlowStore()
    /// Point the store at `Application Support` so the rule lists survive a restart.
    let ruleStore = RuleStore(persistenceURL: RuleStore.defaultPersistenceURL)
    /// Saved compose requests. Plain state, read and written directly by both front
    /// ends, so a CLI write is visible here without an IPC operation.
    let composeStore = ComposeStore(persistenceURL: ComposeStore.defaultPersistenceURL)
    /// Pinned and saved sidebar entries, also kept under `Application Support` so the
    /// collections survive a restart.
    let sidebarMarks = SidebarMarks(
        persistenceURL: Brand.supportDirectory.appendingPathComponent("sidebar-marks.json")
    )

    private var engine: ProxyEngine?
    private var authority: CertificateAuthority?
    /// Background, throttled persistence actor managing the spool and session log.
    private let persistence = FlowPersistence()

    /// Set while this app owns the system proxy, so it can be put back on exit.
    /// Read from the AppKit termination handler, which is not actor-isolated.
    private nonisolated(unsafe) var systemProxyEnabledByApp = false
    private static let portDefaultsKey = "ProxyMaxxPort"
    private static let socksPortDefaultsKey = "ProxyMaxxSocksPort"
    private static let upstreamSOCKSDefaultsKey = "ProxyMaxxUpstreamSOCKSHost"
    private static let upstreamSOCKSPortDefaultsKey = "ProxyMaxxUpstreamSOCKSPort"
    private static let touchIDDefaultsKey = "ProxyMaxxUseTouchID"
    private static let http2DecodingDefaultsKey = "ProxyMaxxHTTP2DecodingEnabled"
    private static let http2ClientLegDefaultsKey = "ProxyMaxxHTTP2ClientLegEnabled"
    private static let androidMagiskDefaultsKey = "AndroidEmulatorMagisk"

    init() {
        LogKit.bootstrap()
        let reporting = SentryCrashReportingService(
            dsn: CrashReportingConfiguration.dsn,
            environment: CrashReportingConfiguration.environment
        )
        crashReporting = reporting
        // Consent is read before the SDK is touched, and a launch never rewrites it. A
        // build without a DSN simply reports nothing; another build sharing this app's
        // defaults (a stale bundle with the same identifier) must not be able to clear
        // the answer the user gave here.
        if CrashReportingConsent.shouldStartReporting(isAvailable: reporting.isAvailable) {
            errorReportingEnabled = true
            reporting.enable()
        }
        errorReportingDeclinedAtLaunch = CrashReportingConsent.wasAsked()

        let stored = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
        if (1...65535).contains(stored) {
            port = stored
        }
        let storedSocks = UserDefaults.standard.integer(forKey: Self.socksPortDefaultsKey)
        if (1...65535).contains(storedSocks) {
            socksPort = storedSocks
        }
        if let storedUpstreamHost = UserDefaults.standard.string(forKey: Self.upstreamSOCKSDefaultsKey) {
            upstreamSOCKSHost = storedUpstreamHost
        }
        let storedUpstreamPort = UserDefaults.standard.integer(forKey: Self.upstreamSOCKSPortDefaultsKey)
        if (1...65535).contains(storedUpstreamPort) {
            upstreamSOCKSPort = storedUpstreamPort
        }
        if let storedMagisk = UserDefaults.standard.object(forKey: Self.androidMagiskDefaultsKey) as? Bool {
            androidEnableMagisk = storedMagisk
        }
        if let storedTouchID = UserDefaults.standard.object(forKey: Self.touchIDDefaultsKey) as? Bool {
            useTouchIDForCertificates = storedTouchID
        } else {
            useTouchIDForCertificates = BiometricGate.isAvailable
        }
        if let storedHTTP2 = UserDefaults.standard.object(forKey: Self.http2DecodingDefaultsKey) as? Bool {
            http2DecodingEnabled = storedHTTP2
        }
        if let storedClientLeg = UserDefaults.standard.object(forKey: Self.http2ClientLegDefaultsKey) as? Bool {
            http2ClientLegEnabled = storedClientLeg
        }
        startCaptureMetricsMonitor()
    }

    // MARK: - Capture instrumentation

    /// Reads the capture counters every 5 s and logs one line only when there is
    /// something to explain: pending snapshots, drops, or a spool drain from a CLI-owned
    /// engine. An idle session stays silent, so the report never becomes the noise it is
    /// meant to measure. The line goes to the structured log, not the activity feed,
    /// because republishing `activityLog` here would itself redraw the window.
    private func startCaptureMetricsMonitor() {
        guard captureMetricsTask == nil else { return }
        let period: Double = 5
        captureMetricsTask = Task { @MainActor [weak self] in
            var previous = CaptureMetrics.shared.snapshot()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(period))
                guard let self, !Task.isCancelled else { return }
                let current = CaptureMetrics.shared.snapshot()
                let backlog = current.pendingSnapshots > 0
                    || current.droppedSnapshots > previous.droppedSnapshots
                    || current.ingestDrains > previous.ingestDrains
                if backlog {
                    self.logCaptureCounters(previous: previous, current: current, seconds: period)
                }
                previous = current
            }
        }
    }

    private func logCaptureCounters(previous: CaptureMetrics.Counters, current: CaptureMetrics.Counters, seconds: Double) {
        let enqueued = Self.rate(current.snapshotsEnqueued, previous.snapshotsEnqueued, seconds: seconds)
        let ingested = Self.rate(current.snapshotsIngested, previous.snapshotsIngested, seconds: seconds)
        let writes = Self.rate(current.persistenceWrites, previous.persistenceWrites, seconds: seconds)
        let dropped = current.droppedSnapshots &- previous.droppedSnapshots
        let message = String(
            format: "capture: %.1f snapshots/s in, %.1f handled/s, %d pending, %llu dropped, %.1f persistence writes/s, %d flows",
            enqueued,
            ingested,
            current.pendingSnapshots,
            dropped,
            writes,
            current.flowCount
        )
        LogKit.record(message, component: "App")
    }

    /// A counter that only grows, so a reading that somehow moved backwards reports zero
    /// rather than a wrapped rate.
    private static func rate(_ current: UInt64, _ previous: UInt64, seconds: Double) -> Double {
        guard current >= previous, seconds > 0 else { return 0 }
        return Double(current - previous) / seconds
    }

    // MARK: - Command line

    /// Honour `--autostart` and `--port <n>` so the app can be launched and driven from a script.
    func applyCommandLineOptions() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--port"),
           index + 1 < arguments.count,
           let value = Int(arguments[index + 1]) {
            port = value
        }
        if arguments.contains("--autostart") {
            start()
        }
        if arguments.contains("--install-certificate") {
            if !isRunning { start() }
            installCertificateFromCommandLine()
        }
        if arguments.contains("--uninstall-certificate") {
            if !isRunning { start() }
            uninstallCertificateFromCommandLine()
        }
        if arguments.contains("--android-install") || arguments.contains("--android-revert") {
            if let index = arguments.firstIndex(of: "--android-serial"), index + 1 < arguments.count {
                androidSerial = arguments[index + 1]
            }
            if arguments.contains("--android-no-magisk") {
                androidEnableMagisk = false
            }
            if !isRunning { start() }
            androidRunFromCommandLine(mode: arguments.contains("--android-revert") ? .revert : .auto)
        }
    }

    /// Remove trust non-interactively, for the same scripting reason as the install path.
    private func uninstallCertificateFromCommandLine() {
        guard let der = authority?.certificateDER else {
            lastError = "no certificate authority available"
            return
        }
        let commonName = certificateCommonName
        func report(_ text: String) {
            FileHandle.standardError.write(Data("[cli] \(text)\n".utf8))
            log(text)
        }
        switch Self.runPrivileged({ try CertificateTrust.uninstall(certificateDER: der, commonName: commonName) }) {
        case .success:
            certificateInstalled = CertificateTrust.isInstalled(commonName: commonName)
            report("certificate uninstall done; still trusted=\(certificateInstalled)")
        case .cancelled:
            report("certificate uninstall cancelled")
        case .failure(let message):
            report("certificate uninstall failed: \(message)")
        }
    }

    /// Run the certificate install synchronously, without the interactive gate, so the
    /// flow can be exercised from a script.
    private func installCertificateFromCommandLine() {
        // Report directly on stderr as well: in command-line mode there is no window to
        // read the activity log from.
        func report(_ text: String) {
            FileHandle.standardError.write(Data("[cli] \(text)\n".utf8))
            log(text)
        }

        guard let der = authority?.certificateDER else {
            lastError = "no certificate authority available"
            report("certificate install aborted: no certificate authority (is the proxy running?)")
            return
        }
        let commonName = certificateCommonName

        let started = Date()
        switch Self.installCertificateWithPrivileges(der: der, commonName: commonName, requireBiometrics: false) {
        case .success:
            certificateInstalled = CertificateTrust.isInstalled(commonName: commonName)
            report("certificate install succeeded in \(String(format: "%.1f", Date().timeIntervalSince(started)))s; trusted=\(certificateInstalled)")
        case .cancelled:
            report("certificate install cancelled after \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        case .failure(let message):
            lastError = message
            report("certificate install failed after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(message)")
            reportUnexpectedFailure(
                DiagnosticError(code: "certificate-install-failed", message: message),
                component: "CertKit.Trust",
                operation: "install-certificate-cli",
                errorCode: "certificate-install-failed"
            )
        }
    }

    // MARK: - Proxy lifecycle

    func start() {
        guard !isRunning else { return }
        // One engine, one owner. When another piece of the tool already serves — the
        // ProxyMaxx CLI most often — adopt that engine instead of racing it for the port.
        // ProxyMaxx's own CLI↔app contract is the same shape: the second process attaches,
        // it does not bind. Without this the app reports "port in use" while a healthy
        // proxy is right there on that port.
        if let owner = ProxyRegistry.read() {
            externalOwner = owner
            lastError = nil
            log("The proxy is served by the \(owner.owner == .cli ? "ProxyMaxx CLI" : "app") on 127.0.0.1:\(owner.httpPort) (pid \(owner.pid)); attaching instead of starting a second engine.")
            syncAttachMode()
            return
        }
        guard (1...65535).contains(port) else {
            lastError = L10n.format("error.invalidPort", port)
            return
        }
        if Self.isPortInUse(port) {
            lastError = L10n.format("error.portInUse", port)
            return
        }
        do {
            let authority = try CertificateStorage.loadOrCreate()
            self.authority = authority
            self.certificateCommonName = authority.commonName
            self.certificateInstalled = CertificateTrust.isInstalled(commonName: authority.commonName)
            // The certificate now exists, so a previous "start the proxy first" notice in
            // the Android guide no longer describes the current state.
            self.androidError = nil

            let engine = try ProxyEngine(
                configuration: ProxyConfiguration(
                    host: "127.0.0.1",
                    port: port,
                    socksPort: socksPort,
                    upstreamSOCKS: upstreamSOCKS,
                    http2DecodingEnabled: http2DecodingEnabled,
                    http2ClientLegEnabled: http2ClientLegEnabled
                ),
                authority: authority
            )
            engine.clientResolver = ClientAppResolver()
            engine.sslProxyingPolicy = ruleStore.effectivePolicy
            engine.mapLocalRules = ruleStore.effectiveMapLocalRules
            engine.scriptRules = ruleStore.effectiveScriptRules
            engine.webSocketRules = ruleStore.effectiveWebSocketRules
            engine.breakpointRules = ruleStore.effectiveBreakpointRules
            engine.breakpoints.onChange = { [weak self] snapshots in
                Task { @MainActor [weak self] in
                    self?.pendingBreakpoints = snapshots
                }
            }
            engine.onEvent = { [weak self] event in
                guard let self else { return }
                switch event {
                case .flow(let flow):
                    CaptureMetrics.shared.interval(CaptureSignposts.snapshotEnqueue) {
                        CaptureMetrics.shared.recordSnapshotEnqueued()
                        self.ingestBuffer.enqueue(flow)
                    }
                case .stateChanged(let running, let port):
                    self.enqueueStateChange(running: running, port: port)
                case .diagnostic(let message):
                    self.enqueueDiagnostic(message)
                }
            }
            // Fresh hand-off buffer before the first snapshot, so a reader never replays
            // a previous run's flows as if they were just captured.
            persistence.resetSynchronously()
            ingestBuffer.clear()
            startIngestDrainLoop()
            try engine.start()
            self.engine = engine
            self.port = engine.boundPort ?? port
            self.boundSocksPort = engine.boundSocksPort
            self.isRunning = true
            self.externalOwner = nil
            self.flowStore.setCapturing(true)
            self.publishOwnershipAndBeginConsuming(engine: engine)
            self.startDeviceMonitor()
            // One certificate check per start: a reboot clears the system store, and repairing
            // it here means capture works before the user opens the guide.
            self.refreshAndroidDevices()
            self.syncAttachMode()
            self.log("Proxy listening on 127.0.0.1:\(self.port)")
            if let boundSocksPort = engine.boundSocksPort {
                let moved = boundSocksPort == socksPort ? "" : " (port \(socksPort) was taken)"
                self.log("SOCKS5 listening on 127.0.0.1:\(boundSocksPort)\(moved)")
            }
        } catch {
            self.lastError = "\(error)"
            self.log("Failed to start: \(error)")
            self.reportUnexpectedFailure(
                error,
                component: "ProxyKit.Engine",
                operation: "start",
                errorCode: "proxy-start-failed"
            )
        }
    }

    func stop() {
        engine?.stop()
        engine = nil
        pendingBreakpoints = []
        stopIngestDrainLoop()
        flushIngestBuffer()
        flushDiagnostics()
        isRunning = false
        boundSocksPort = nil
        stopDeviceMonitor()
        flowStore.setCapturing(false)
        Task {
            await persistence.drainAndClear()
        }
        retractOwnership()
        if systemProxyEnabled {
            setSystemProxy(false)
        }
        syncAttachMode()
        log("Proxy stopped")
    }

    func clearSession() {
        ingestBuffer.clear()
        flowStore.clear()
    }

    /// Push the current rule sets into the running engine.
    func applyRules() {
        engine?.sslProxyingPolicy = ruleStore.effectivePolicy
        engine?.mapLocalRules = ruleStore.effectiveMapLocalRules
        engine?.blockListRules = ruleStore.effectiveBlockListRules
        engine?.allowListRules = ruleStore.effectiveAllowListRules
        engine?.mapRemoteRules = ruleStore.effectiveMapRemoteRules
        engine?.inletRules = ruleStore.effectiveInletRules
        engine?.dnsRules = ruleStore.effectiveDnsRules
        engine?.throttlingRules = ruleStore.effectiveThrottlingRules
        engine?.scriptRules = ruleStore.effectiveScriptRules
        engine?.webSocketRules = ruleStore.effectiveWebSocketRules
        engine?.breakpointRules = ruleStore.effectiveBreakpointRules
    }

    @discardableResult
    func resumeBreakpoint(id: UUID, editedRequest: HTTPRequest? = nil, editedResponse: HTTPResponse? = nil) -> Bool {
        engine?.breakpoints.resume(id: id, editedRequest: editedRequest, editedResponse: editedResponse) ?? false
    }

    @discardableResult
    func respondBreakpoint(id: UUID, with response: HTTPResponse) -> Bool {
        engine?.breakpoints.respond(id: id, with: response) ?? false
    }

    @discardableResult
    func abortBreakpoint(id: UUID) -> Bool {
        engine?.breakpoints.abort(id: id) ?? false
    }

    func resumeAllBreakpoints() {
        engine?.breakpoints.resumeAll()
    }

    func abortAllBreakpoints() {
        engine?.breakpoints.abortAll()
    }

    /// Create a Breakpoint rule targeting `flow`'s URL and method and open the Breakpoint sheet.
    func addBreakpointForFlow(_ flow: Flow) {
        let cleanedURL = flow.url
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        let parsedURL = URL(string: flow.url)
        let path = parsedURL?.path ?? ""
        let host = parsedURL?.host ?? ""
        let ruleName = path.isEmpty || path == "/" ? host : path
        let rule = BreakpointRule(
            name: ruleName.isEmpty ? cleanedURL : ruleName,
            method: MethodMatch(flow.method),
            url: cleanedURL,
            matchStyle: .wildcard,
            includePath: true,
            breakOnRequest: true,
            breakOnResponse: true
        )
        ruleStore.isBreakpointEnabled = true
        ruleStore.addBreakpointRule(rule)
        applyRules()
        showBreakpointWindow = true
    }

    func mapFlowToMapLocal(_ flow: Flow) {
        let filePath = MapLocalView.generateDefaultFile()

        // Write the body decoded so the file is editable; the Content-Encoding header
        // then describes bytes that are no longer there, so it is dropped with it.
        let decodedBody = flow.response.flatMap { ContentDecoding.decode($0.body, encoding: $0.contentEncoding) }

        var content = "HTTP/1.1 \(flow.statusCode ?? 200) OK\r\n"
        if let response = flow.response {
            for header in response.headers.entries {
                if decodedBody != nil, header.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame { continue }
                content += "\(header.name): \(header.value)\r\n"
            }
        }
        content += "\r\n"
        let body = decodedBody ?? flow.response?.body ?? Data()
        if !body.isEmpty {
            if let prettyJSON = BodyFormatting.prettyJSON(body) {
                content += prettyJSON
            } else if let bodyStr = String(data: body, encoding: .utf8) {
                content += bodyStr
            }
        }
        
        do {
            try content.write(toFile: filePath, atomically: true, encoding: .utf8)
        } catch {
            lastError = "\(error)"
            log("Map Local write failed: \(error)")
            reportUnexpectedFailure(
                error,
                component: "RuleKit.MapLocal",
                operation: "write-rule-response",
                errorCode: "map-local-write-failed"
            )
        }

        let parsedURL = URL(string: flow.url)
        let cleanedURL = flow.url
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        
        let path = parsedURL?.path ?? ""
        let host = parsedURL?.host ?? ""
        let ruleName = path.isEmpty || path == "/" ? host : path
        
        let rule = MapLocalRule(
            name: ruleName.isEmpty ? cleanedURL : ruleName,
            url: cleanedURL,
            matchStyle: .wildcard,
            includePath: true,
            destination: .file(filePath)
        )
        
        ruleStore.addMapLocalRule(rule)
        applyRules()
        showMapLocalWindow = true
    }

    /// Open the Diff window with `flow` already on the left, so a right-click on a row
    /// asks only for the other side.
    func compareFlow(_ flow: Flow) {
        diffSeed = flow
        showDiffWindow = true
    }

    /// Open Compose seeded from a capture: replay with an edit.
    func composeFlow(_ flow: Flow) {
        composeSeed = flow
        showComposeWindow = true
    }

    /// Export `flows` as an HTTP Archive, the format browser devtools, Charles,
    /// Proxyman and mitmproxy read.
    ///
    /// The panel asks for a destination first, because a HAR of a busy session is
    /// large and writing it before knowing where it goes would leave a stray file
    /// on any cancellation.
    func exportHAR(_ flows: [Flow], suggestedName: String = "proxyMaxx-capture") {
        guard !flows.isEmpty else {
            lastError = L10n.string("exportHAR.empty")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedName + ".har"
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        do {
            try HARExporter.write(flows, to: destination, creatorVersion: InstalledVersion.info().version)
            log("Exported \(flows.count) flow\(flows.count == 1 ? "" : "s") to \(destination.path)")
        } catch {
            lastError = "\(error)"
            log("HAR export failed: \(error)")
            reportUnexpectedFailure(
                error,
                component: "RuleKit.HARExport",
                operation: "export-har",
                errorCode: "har-export-failed"
            )
        }
    }

    // MARK: - System proxy

    func setSystemProxy(_ enabled: Bool) {
        if enabled, !certificateInstalled {
            systemProxyEnabled = false
            trustCertificateRequired = true
            log("System proxy not enabled: the root certificate is not trusted")
            return
        }
        trustCertificateRequired = false
        // Point the system at whichever engine is actually listening — ours, or the CLI
        // we attached to — so the toggle is honest in both modes.
        let port = activeProxyPort
        Task.detached {
            let outcome = Self.applySystemProxy(enabled: enabled, port: port)
            await MainActor.run {
                switch outcome {
                case .success:
                    self.systemProxyEnabled = enabled
                    self.systemProxyEnabledByApp = enabled
                    self.staleSystemProxy = false
                    self.log(enabled ? "System proxy enabled" : "System proxy disabled")
                    self.publishBrowserBridgeState()
                case .cancelled:
                    self.systemProxyEnabled = false
                    self.log("System proxy change cancelled")
                case .failure(let message):
                    self.systemProxyEnabled = false
                    self.lastError = message
                    self.log("System proxy change failed: \(message)")
                }
            }
        }
    }

    /// Apply the system proxy. `networksetup` needs no administrator rights, so this is
    /// silent; it escalates internally only if the OS refuses.
    nonisolated static func applySystemProxy(enabled: Bool, port: Int) -> PrivilegedOutcome {
        runPrivileged {
            if enabled {
                try SystemProxy.enable(host: "127.0.0.1", port: port)
            } else {
                try SystemProxy.disable()
            }
        }
    }

    func refreshSystemProxyState() {
        systemProxyEnabled = SystemProxy.isEnabled(host: "127.0.0.1", port: activeProxyPort)
    }

    // MARK: - Browser companion

    /// Manifests written by the last install, so the log can name the browsers reached.
    @Published private(set) var browserBridgeManifests: [String] = []

    /// The installed artifacts' folder and browsers reached by the native host installer.
    @Published private(set) var browserExtensionPath: String?
    @Published private(set) var browserExtensionBrowsers: [String] = []

    /// What the last install's bridge check found. Named in the panel because a bridge that
    /// does not answer is invisible everywhere else: the browser looks fine and the only
    /// symptom is a popup that says the app cannot be reached.
    @Published private(set) var browserBridgeCheck: String?

    /// The two companion panels. Held here so the menu can open them, and so a panel stays
    /// readable while the person switches to the browser or Finder.
    @Published var showBrowserExtensionPanel = false
    @Published var showCommandLinePanel = false

    /// The CLI that travels with the app. Resolved on demand because a bundled app and
    /// `swift run` keep it in different places, and a missing artifact should be named.
    var commandLineToolURL: URL { CLICompanion.binaryURL() }

    /// Publish proxy state for the browser extension's native messaging host to read.
    ///
    /// The host is stateless on purpose, so this file is the whole contract: the extension
    /// asks, the host answers from here. Cheap enough to write on every state change, and
    /// it is what turns "App not running" into a real port and CA verdict in the popup.
    func publishBrowserBridgeState() {
        BrowserBridge.publish(
            BrowserBridge.State(
                httpPort: activeProxyPort,
                socksPort: isRunning ? (boundSocksPort ?? socksPort) : nil,
                running: isRunning || isAttachedToExternalOwner,
                caTrusted: certificateInstalled,
                systemProxy: systemProxyEnabled
            )
        )
    }

    /// Stage both browser artifacts and native host manifests, then show installation steps.
    func installBrowserExtension() {
        guard let hostBinary = BrowserBridge.resolveHostBinary() else {
            lastError = L10n.string("error.bridgeMissing")
            return
        }
        browserBridgeCheck = nil

        let written: [BrowserBridge.InstalledManifest]
        do {
            written = try BrowserBridge.installNativeMessagingHost(hostBinary: hostBinary)
        } catch {
            lastError = "\(error)"
            log("Browser bridge install failed: \(error)")
            return
        }
        browserBridgeManifests = written.map(\.manifest.path)
        browserExtensionBrowsers = written.map(\.browser)
        publishBrowserBridgeState()

        // A manifest that was written is not a channel that answers. Say which of the two
        // this is now, so a silent bridge is caught here instead of in the popup later.
        switch BrowserBridge.verifyHost(hostBinary: hostBinary) {
        case .answered(let port):
            browserBridgeCheck = port.map { L10n.format("browser.panel.bridgeReady", String($0)) }
                ?? L10n.string("browser.panel.bridgeIdle")
            log("Browser bridge verified.")
        case .failed(let reason):
            browserBridgeCheck = L10n.format("browser.panel.bridgeBroken", reason)
            log("Browser bridge check failed: \(reason)")
        }

        let extensionURL: URL
        do {
            extensionURL = try BrowserBridge.installExtensions()
        } catch {
            lastError = "\(error)"
            log("Browser extension install failed: \(error)")
            return
        }

        browserExtensionPath = extensionURL.path
        log("Installed the browser extension at \(extensionURL.path).")
        showBrowserExtensionPanel = true
    }

    // MARK: - Privileged operations

    enum PrivilegedOutcome {
        case success
        case cancelled
        case failure(String)
    }

    nonisolated static func runPrivileged(_ operation: () throws -> Void) -> PrivilegedOutcome {
        do {
            try operation()
            return .success
        } catch ShellError.userCancelled {
            return .cancelled
        } catch {
            return .failure("\(error)")
        }
    }


    /// Put the system proxy back before the process exits.
    ///
    /// Called from the AppKit termination handler, so it must not hop actors; leaving the
    /// machine pointed at a dead port would break networking until it is repaired by hand.
    nonisolated func restoreSystemProxyBeforeExit() {
        guard systemProxyEnabledByApp else { return }
        systemProxyEnabledByApp = false
        // No privileges needed, so this is instant and silent even on Cmd+Q.
        try? SystemProxy.disable()
    }

    /// Notice a system proxy left behind by a previous run that did not shut down cleanly.
    func detectStaleSystemProxy() {
        guard !isRunning else {
            staleSystemProxy = false
            return
        }
        guard let current = try? SystemProxy.currentWebProxy() else {
            staleSystemProxy = false
            return
        }
        // Only flag the setting when nothing at all answers on it. In attach mode the CLI's
        // engine is a live listener, so a system proxy pointing there is not stale.
        let activePort = activeProxyPort
        staleSystemProxy = current.host == "127.0.0.1"
            && current.port == activePort
            && !Self.isPortInUse(activePort)
        if staleSystemProxy {
            log("System proxy still points at 127.0.0.1:\(activePort) with no listener — press Restore to repair it.")
        }
    }

    /// Clear a leftover system proxy setting.
    func restoreSystemProxy() {
        staleSystemProxy = false
        setSystemProxy(false)
    }

    /// True when something is already accepting connections on `127.0.0.1:port`.
    static func isPortInUse(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(truncatingIfNeeded: port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    // MARK: - Certificate

    func installCertificate() {
        guard let authority else {
            lastError = L10n.string("error.startForCA")
            return
        }
        let der = authority.certificateDER
        let commonName = authority.commonName
        let requireBiometrics = useTouchIDForCertificates
        Task.detached {
            let outcome = Self.installCertificateWithPrivileges(
                der: der,
                commonName: commonName,
                requireBiometrics: requireBiometrics
            )
            await MainActor.run {
                switch outcome {
                case .success:
                    self.certificateInstalled = true
                    self.trustCertificateRequired = false
                    self.log("Root certificate installed and trusted")
                    self.publishBrowserBridgeState()
                case .cancelled:
                    self.log("Certificate installation cancelled")
                case .failure(let message):
                    self.certificateInstalled = false
                    self.lastError = message
                    self.log("Certificate installation failed: \(message)")
                    self.reportUnexpectedFailure(
                        DiagnosticError(code: "certificate-install-failed", message: message),
                        component: "CertKit.Trust",
                        operation: "install-certificate",
                        errorCode: "certificate-install-failed"
                    )
                }
            }
        }
    }

    /// Trust the CA.
    ///
    /// On first use the helper installation and the trust change share one approval: the
    /// install script performs both, because macOS only allows a trust change from a
    /// process holding a GUI-session authorization. Afterwards the helper is tried first
    /// and a prompt is used only if it refuses (as it must for trust settings).
    nonisolated static func installCertificateWithPrivileges(
        der: Data,
        commonName: String,
        requireBiometrics: Bool = false
    ) -> PrivilegedOutcome {
        if requireBiometrics, !BiometricGate.authorize(reason: L10n.string("error.authoriseTrust")) {
            return .cancelled
        }
        return runPrivileged { try CertificateTrust.install(certificateDER: der, commonName: commonName) }
    }

    func uninstallCertificate() {
        let commonName = certificateCommonName
        guard let der = authority?.certificateDER else {
            lastError = L10n.string("error.startForCert")
            return
        }
        let requireBiometrics = useTouchIDForCertificates
        Task.detached {
            let outcome: PrivilegedOutcome
            if requireBiometrics,
               !BiometricGate.authorize(reason: L10n.string("error.authoriseRemove")) {
                outcome = .cancelled
            } else {
                outcome = Self.runPrivileged {
                    try CertificateTrust.uninstall(certificateDER: der, commonName: commonName)
                }
            }
            await MainActor.run {
                switch outcome {
                case .success:
                    self.certificateInstalled = false
                    self.log("Root certificate removed")
                case .cancelled:
                    break
                case .failure(let message):
                    self.lastError = message
                    self.log("Certificate removal failed: \(message)")
                    self.reportUnexpectedFailure(
                        DiagnosticError(code: "certificate-remove-failed", message: message),
                        component: "CertKit.Trust",
                        operation: "remove-certificate",
                        errorCode: "certificate-remove-failed"
                    )
                }
            }
        }
    }

    /// Write the root CA as PEM. The Android Chrome/Chromium builds take a PEM in `.crt`,
    /// and macOS and most other tools read it too.
    func exportCertificate(to url: URL) {
        guard let authority else {
            lastError = L10n.string("error.startForCertShort")
            return
        }
        do {
            try CertificateStorage.exportPEM(authority, to: url)
            log("Exported certificate to \(url.path)")
        } catch {
            lastError = "\(error)"
            reportUnexpectedFailure(
                error,
                component: "CertKit.Storage",
                operation: "export-certificate",
                errorCode: "certificate-export-failed"
            )
        }
    }

    // MARK: - Android setup

    /// Re-read the connected devices. The guide refreshes this when it opens and after each
    /// run. `adb devices` is a process launch, so it goes off the main actor; so does the
    /// one-shell root probe, which is only sent for the selected device.
    func refreshAndroidDevices() {
        androidProbeTask?.cancel()
        androidProbeTask = Task { @MainActor [weak self] in
            let listed = await Task.detached { AndroidToolchain.devices() }.value
            guard !Task.isCancelled, let self else { return }
            let running = await Task.detached { AndroidToolchain.runningSerials(in: listed) }.value
            guard !Task.isCancelled else { return }
            self.applyAndroidDevices(listed, running: running)
        }
    }

    /// `refreshAndroidDevices` with the pieces the caller already has, split out so the
    /// selection rules are readable on their own.
    ///
    /// The current target is kept while it is still listed. Unplugging the last device does
    /// not invent a selection, and a refresh during a run does not move the target out from
    /// under the run that is using it.
    private func applyAndroidDevices(_ listed: [AndroidDevice], running: Set<String>) {
        androidDevices = listed
        androidRunningSerials = running
        let selectionValid = androidSerial.map { serial in listed.contains { $0.serial == serial } } ?? false
        if !selectionValid, !androidBusy {
            androidSerial = AndroidToolchain.preferredDevice(in: listed)?.serial
        }
        refreshAndroidRootState()
        refreshAndroidCertificateState()
    }

    /// Ask the selected device whether the ProxyMaxx CA is in its system trust store.
    ///
    /// One `adb shell test` per refresh, keyed on the selected serial so a late answer for a
    /// device the user has since switched away from is dropped. A probe that cannot run
    /// leaves the answer nil rather than claiming the certificate is missing.
    private func refreshAndroidCertificateState() {
        guard let serial = androidSerial else {
            androidSystemCertificateInstalled = nil
            androidTunnelInstalled = nil
            return
        }
        let pem = authority?.certificatePEM
            ?? (try? CertificateStorage.loadOrCreate())?.certificatePEM
        Task { @MainActor [weak self] in
            let state = await Task.detached { () -> (installed: Bool?, tunnel: Bool?) in
                let installed: Bool?
                if let pem,
                   let fileName = AndroidCertificateProbe.systemStoreFileName(forPEMCertificate: pem) {
                    installed = AndroidCertificateProbe.systemStoreHasCertificate(serial: serial, fileName: fileName)
                } else {
                    installed = nil
                }
                return (installed, AndroidCertificateProbe.tunnelInstalled(serial: serial))
            }.value
            guard let self, self.androidSerial == serial else { return }
            self.androidSystemCertificateInstalled = state.installed
            self.androidTunnelInstalled = state.tunnel
            if state.installed == false, state.tunnel == true {
                self.repairAndroidCertificateAutomatically(serial: serial)
            }
        }
    }

    /// Put the CA back on a device that was set up before and lost it to a reboot.
    ///
    /// Only the certificate step runs: the proxy and the tunnel are already in place, and a
    /// full install would restart the app the user is debugging. Root is taken first with
    /// `adb root`, which changes nothing on the device. When that fails the only route is
    /// Magisk, which cold-boots the AVD — far too disruptive to start on its own — so the
    /// banner's button is left as the way to ask for it.
    private func repairAndroidCertificateAutomatically(serial: String) {
        guard !androidBusy,
              authority != nil,
              androidMode != .manual,
              androidMode != .revert,
              !androidAutoRepairedSerials.contains(serial) else { return }
        androidAutoRepairedSerials.insert(serial)

        Task { @MainActor [weak self] in
            let rooted = await Task.detached { AndroidToolchain.ensureRootShell(serial: serial) }.value
            guard let self, self.androidSerial == serial, !self.androidBusy,
                  self.androidMode != .manual, self.androidMode != .revert else { return }
            guard rooted else {
                self.appendAndroidLog([L10n.string("android.emulator.autoRepairNeedsRoot")])
                return
            }
            self.androidShowsOutput = true
            self.appendAndroidLog([L10n.string("android.emulator.autoRepair")])
            self.runAndroid(mode: self.androidMode, certificateOnly: true)
        }
    }

    /// Ask the selected device whether its shell is root. Off the main actor, because it is
    /// an `adb shell` launch; the answer only changes the chip, so it may arrive late.
    private func refreshAndroidRootState() {
        guard let serial = androidSerial else {
            androidRooted = false
            return
        }
        Task { @MainActor [weak self] in
            let rooted = await Task.detached { AndroidToolchain.hasRootShell(serial: serial) }.value
            guard let self, self.androidSerial == serial else { return }
            self.androidRooted = rooted
        }
    }

    var androidSelectedDevice: AndroidDevice? {
        androidDevices.first { $0.serial == androidSerial }
    }

    var androidSelectedDeviceIsRunning: Bool {
        guard let serial = androidSerial else { return false }
        return androidRunningSerials.contains(serial)
    }

    /// True when the target is set up for capture but its system trust store no longer holds
    /// the ProxyMaxx CA — what an emulator reboot leaves behind. Manual and Revert do not
    /// install anything, so the warning would have nothing to act on there; a device with no
    /// tunnel app was never set up, so it has no missing certificate to repair.
    var androidNeedsCertificateRepair: Bool {
        guard !androidBusy, androidSelectedDevice != nil else { return false }
        guard androidMode != .manual, androidMode != .revert else { return false }
        guard androidFinished || androidTunnelInstalled == true else { return false }
        return androidSystemCertificateInstalled == false
    }

    /// The install's steps, from the script's own numbered lines.
    var androidProgress: AndroidInstallProgress {
        AndroidInstallProgress(log: androidLog)
    }

    // MARK: - Connected devices

    /// Refresh the device list now and keep refreshing it while the proxy runs.
    ///
    /// The list is read off the main actor: `adb devices -l` is a process launch, and the
    /// app's window redraws while capture is on.
    func startDeviceMonitor() {
        guard deviceMonitorTask == nil else { return }
        deviceMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshConnectedDevices()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        refreshConnectedDevices()
    }

    func stopDeviceMonitor() {
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        connectedDevices = []
        Self.resetDeviceCache()
    }

    private func refreshConnectedDevices() {
        guard deviceMonitorTask != nil || isRunning else { return }
        Task.detached(priority: .utility) {
            let devices = AndroidToolchain.runningDevices()
            await MainActor.run {
                guard devices != self.connectedDevices else { return }
                self.connectedDevices = devices
                Self.resetDeviceCache()
                self.log("Connected devices: " + (devices.isEmpty ? "none" : devices.map(\.displayName).joined(separator: ", ")))
                self.labelUnlabelledFlows(devices: devices)
            }
        }
    }

    /// Resolve a peer address to a device. Runs off the main actor, from the engine.
    ///
    /// An emulator reaches this Mac as `10.0.2.2`, which every emulator shares, so the first
    /// running emulator owns that address and stays the owner until it stops. A physical
    /// device on the same Wi-Fi arrives as the Mac's LAN address, which every device shares
    /// too; that address is left unlabelled rather than guessed onto one of them, so the
    /// sidebar never claims a device the flow may not have come from.
    nonisolated private static func matchDevice(_ peer: String) -> ConnectedDevice? {
        if Flow.isLoopback(peer) { return nil }
        deviceCacheLock.lock()
        let cached = deviceByAddress[peer]
        deviceCacheLock.unlock()
        if let cached { return cached }

        guard let device = AndroidToolchain.runningDevices()
            .first(where: { AndroidToolchain.isEmulatorAddress(peer) && $0.isEmulator })
        else { return nil }
        let resolved = ConnectedDevice(
            serial: device.serial,
            name: device.displayName,
            address: peer,
            isEmulator: device.isEmulator
        )
        deviceCacheLock.lock()
        deviceByAddress[peer] = resolved
        deviceCacheLock.unlock()
        return resolved
    }

    /// The device that owns loopback-relayed traffic: the first running emulator.
    ///
    /// qemu's relay (`netsimd`) reaches this Mac over loopback whatever address the device was
    /// given, so nothing on the socket names the device. A single running emulator is the only
    /// owner that connection can have; with none running, the flow stays unlabelled rather than
    /// being credited to whatever process happens to hold the socket.
    nonisolated private static func emulatorRelayDevice() -> ConnectedDevice? {
        deviceCacheLock.lock()
        let cached = deviceByAddress["loopback"]
        deviceCacheLock.unlock()
        if let cached { return cached }
        guard let emulator = AndroidToolchain.runningDevices().first(where: \.isEmulator) else {
            return nil
        }
        let device = ConnectedDevice(
            serial: emulator.serial,
            name: emulator.displayName,
            address: AndroidToolchain.hostAddress(forEmulator: true),
            isEmulator: true
        )
        deviceCacheLock.lock()
        deviceByAddress["loopback"] = device
        deviceCacheLock.unlock()
        return device
    }

    nonisolated private static func resetDeviceCache() {
        deviceCacheLock.lock()
        deviceByAddress.removeAll()
        deviceCacheLock.unlock()
    }

    /// Label flows that arrived before their device was known (an emulator started after the
    /// connection, or `adb` appeared late). A flow keeps its label once it has one.
    private func labelUnlabelledFlows(devices: [AndroidDevice]) {
        guard !devices.isEmpty else { return }
        for flow in flowStore.flows where flow.connectedDevice == nil {
            guard let address = flow.clientAddress,
                  let device = Self.matchDevice(Flow.remotePeer(of: address) ?? "") else { continue }
            DeviceAttribution.record(device, for: flow.id)
        }
    }

    /// The host address the selected device will use, for display in the guide.
    var androidHostAddress: String {
        AndroidToolchain.hostAddress(forEmulator: androidSelectedDevice?.isEmulator ?? true)
    }

    /// The exact command Manual mode shows. Nil when the resources are not bundled.
    func androidCommandPreview() -> String? {
        guard let script = try? AndroidResources.installerScript() else { return nil }
        let paths = AndroidInstallPaths(
            script: script,
            certificate: nil,
            tunnelAPK: AndroidResources.tunnelAPK(),
            magisk: AndroidResources.magiskAssets()
        )
        return AndroidInstaller.commandLine(for: androidRequest(mode: androidMode), paths: paths)
    }

    func androidRequest(mode: AndroidInstallMode, certificateOnly: Bool = false) -> AndroidInstallRequest {
        // Revert has to name the installed certificate in order to remove it, so the authority is
        // loaded even when the proxy is not running.
        let certificatePEM = authority?.certificatePEM
            ?? (try? CertificateStorage.loadOrCreate())?.certificatePEM
        return AndroidInstallRequest(
            mode: mode,
            host: androidHostAddress,
            httpPort: port,
            socksPort: boundSocksPort ?? socksPort,
            certificatePEM: certificatePEM,
            includePhysical: androidIncludePhysical,
            enableMagisk: androidEnableMagisk,
            serial: androidSerial,
            stateDirectory: AndroidInstaller.stateDirectory(),
            certificateOnly: certificateOnly
        )
    }

    func installCertificateOnAndroid() {
        androidShowsOutput = true
        runAndroid(mode: androidMode)
    }

    func revertAndroidChanges() {
        androidShowsOutput = true
        runAndroid(mode: .revert)
    }

    private func runAndroid(mode: AndroidInstallMode, certificateOnly: Bool = false) {
        guard !androidBusy else { return }

        if mode == .manual {
            guard let command = androidCommandPreview() else {
                androidError = "\(AndroidResourceError.resourcesMissing)"
                return
            }
            androidError = nil
            androidFinished = false
            androidLog = [L10n.string("error.runInTerminal"), "", command]
            return
        }

        guard AndroidToolchain.adbPath() != nil else {
            androidError = L10n.string("error.adbMissing")
            return
        }
        guard let device = androidSelectedDevice else {
            androidError = L10n.string("error.noDevice")
            return
        }
        if mode != .revert, authority == nil {
            androidError = L10n.string("error.startForCertShort")
            return
        }
        androidError = nil
        androidFinished = false

        let request = androidRequest(mode: mode, certificateOnly: certificateOnly)
        let logURL = request.stateDirectory.appendingPathComponent("run.log")
        try? FileManager.default.createDirectory(at: request.stateDirectory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: logURL)

        androidLog = []
        appendAndroidLog([
            mode == .revert
                ? L10n.format("error.revertingOn", device.displayName)
                : L10n.format("error.installingOn", device.displayName, request.host, request.httpPort, request.socksPort),
        ])
        if request.enableMagisk {
            appendAndroidLog([L10n.string("error.playAVDNotice")])
        }
        androidBusy = true
        beginStreamingAndroidLog(at: logURL)

        Task.detached {
            do {
                try AndroidInstaller.run(request, logURL: logURL)
                await MainActor.run {
                    self.androidBusy = false
                    self.androidError = nil
                    self.androidFinished = true
                    self.appendAndroidLog([L10n.string("error.finished")])
                    self.log(mode == .revert ? "Android changes reverted" : "Android setup finished")
                    self.refreshAndroidDevices()
                }
            } catch {
                await MainActor.run {
                    self.androidBusy = false
                    self.androidError = "\(error)"
                    self.appendAndroidLog([L10n.format("error.failed", "\(error)")])
                    self.refreshAndroidDevices()
                }
            }
        }
    }

    /// Tail the installer's log file so the guide fills in while the script is still working.
    private func beginStreamingAndroidLog(at url: URL) {
        androidStreamTask?.cancel()
        androidStreamTask = Task { @MainActor in
            var seen = 0
            while androidBusy {
                seen = consumeAndroidLog(at: url, from: seen)
                try? await Task.sleep(for: .milliseconds(400))
            }
            _ = consumeAndroidLog(at: url, from: seen)
        }
    }

    private func consumeAndroidLog(at url: URL, from seen: Int) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.count > seen else { return seen }
        appendAndroidLog(
            String(text.dropFirst(seen))
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        )
        return text.count
    }

    private func appendAndroidLog(_ lines: [String]) {
        let addition = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !addition.isEmpty else { return }
        androidLog.append(contentsOf: addition)
        if androidLog.count > 800 {
            androidLog.removeFirst(androidLog.count - 800)
        }
    }

    /// Run one Android operation to completion and report on stderr, so the feature can be
    /// exercised from a script with no window involved.
    private func androidRunFromCommandLine(mode: AndroidInstallMode) {
        func report(_ text: String) {
            FileHandle.standardError.write(Data("[cli] \(text)\n".utf8))
            log(text)
        }

        refreshAndroidDevices()
        if androidSerial == nil {
            androidSerial = androidDevices.first?.serial
        }

        let request = androidRequest(mode: mode)
        let logURL = request.stateDirectory.appendingPathComponent("run.log")
        try? FileManager.default.createDirectory(at: request.stateDirectory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: logURL)
        report("android mode=\(mode.rawValue) serial=\(androidSerial ?? "-") host=\(request.host) http=\(request.httpPort) socks=\(request.socksPort)")

        var failureMessage: String?
        do {
            try AndroidInstaller.run(request, logURL: logURL)
        } catch {
            failureMessage = "\(error)"
        }

        if let text = try? String(contentsOf: logURL, encoding: .utf8) {
            for line in text.split(separator: "\n") { report(String(line)) }
        }

        if let failureMessage = failureMessage {
            lastError = failureMessage
            report("android \(mode.rawValue) failed: \(failureMessage)")
        } else {
            report("android \(mode.rawValue) succeeded")
        }
    }

    // MARK: - Cross-tool ownership (GUI ↔ CLI)

    /// Release the ownership record and stop the watchers on quit, so a subsequent
    /// `proxymaxx-cli serve` or app launch is not told the port is still ours.
    func flushCrossToolStateBeforeExit() {
        retractOwnership()
        externalWatchTask?.cancel()
        externalWatchTask = nil
        stopFlowIngest()
        // Only the engine host writes snapshots; clear them so the next run does not
        // replay this session's flows.
        if isRunning {
            persistence.clearSynchronously()
        }
    }

    /// Set when `proxymaxx-cli serve` currently owns the proxy, so the window can say so
    /// instead of pretending the engine is dead. Mirrors ProxyMaxx: one engine, one
    /// owner, other tools attach.
    @Published private(set) var externalOwner: ProxyRegistryEntry?

    /// True while another engine (the CLI) serves and this app has adopted it rather than
    /// binding its own. The window reports that engine's address, not "Not running".
    var isAttachedToExternalOwner: Bool { externalOwner != nil && !isRunning }

    /// The address a client should use right now — this app's port when its engine is up,
    /// otherwise the external engine's port, so the status line and the System Proxy
    /// toggle agree with whatever is actually listening.
    var activeProxyPort: Int { isRunning ? port : (externalOwner?.httpPort ?? port) }

    /// Adopt the owning engine once, without waiting for the poll, so the first frame
    /// after launch is correct.
    func refreshExternalOwner() {
        let owner = isRunning ? nil : ProxyRegistry.read()
        // Assigning an unchanged value still fires `objectWillChange`, which re-rendered
        // the whole window every two seconds and closed any open menu mid-hover.
        if owner != externalOwner { externalOwner = owner }
        syncAttachMode()
    }

    /// Keep the window's read side in step with who owns the engine: while attached,
    /// stream the other front-end's flows in and report that capture is live; the
    /// moment this app hosts its own engine, stop reading the shared spool so its
    /// flows are not ingested twice.
    private func syncAttachMode() {
        if isAttachedToExternalOwner {
            flowStore.setCapturing(true)
            startFlowIngestIfAttached()
        } else {
            stopFlowIngest()
        }
        // Whoever owns the engine, the browser companion should hear about it.
        publishBrowserBridgeState()
    }

    private func startFlowIngestIfAttached() {
        guard flowIngestTask == nil else { return }
        flowIngestTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let pending = FlowSpool.pendingURLs()
                if !pending.isEmpty {
                    let urls = Array(pending.prefix(200))
                    var decoded: [Flow] = []
                    decoded.reserveCapacity(urls.count)
                    CaptureMetrics.shared.interval(CaptureSignposts.ingestDrain) {
                        for url in urls {
                            if let flow = FlowSpool.read(url) {
                                decoded.append(flow)
                            }
                            FlowSpool.remove(url)
                        }
                    }
                    if !decoded.isEmpty {
                        await self?.applyExternalFlows(decoded)
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func stopFlowIngest() {
        flowIngestTask?.cancel()
        flowIngestTask = nil
    }

    @MainActor
    private func applyExternalFlows(_ decoded: [Flow]) {
        guard !decoded.isEmpty else { return }
        CaptureMetrics.shared.interval(CaptureSignposts.ingestUpsert) {
            flowStore.upsert(decoded)
        }
        CaptureMetrics.shared.recordIngestDrain(snapshots: decoded.count, flowCount: flowStore.flows.count)
    }

    /// Stop the CLI-owned engine and bind this app's own, the reverse of the attach path.
    /// The registry records the writer's pid, so this signals a process this tool started
    /// rather than blindly grabbing a busy port.
    func takeOverExternalProxy() {
        guard !isRunning else { return }
        guard let owner = externalOwner ?? ProxyRegistry.read(),
              owner.pid > 0,
              owner.pid != Int(ProcessInfo.processInfo.processIdentifier)
        else {
            start()
            return
        }
        let port = owner.httpPort
        kill(pid_t(owner.pid), SIGTERM)
        log("Asked the \(owner.owner == .cli ? "ProxyMaxx CLI" : "other app") (pid \(owner.pid)) to stop; taking over 127.0.0.1:\(port).")
        Task { @MainActor in
            // Give it up to ~5 s to release the port and the ownership record.
            for _ in 0..<50 {
                if ProxyRegistry.read() == nil && !Self.isPortInUse(port) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self.externalOwner = ProxyRegistry.read()
            if self.externalOwner == nil {
                self.start()
            } else {
                self.lastError = L10n.format("error.portHeld", port)
            }
        }
    }

    /// Set after this run publishes `owner = .app`, so exit paths only clear what they wrote.
    private var registryWritten = false
    private var externalWatchTask: Task<Void, Never>?
    private var commandConsumerTask: Task<Void, Never>?
    /// Reads the shared flow spool while the app is attached to a CLI-owned engine.
    private var flowIngestTask: Task<Void, Never>?
    /// Reports capture counters every 5 s while there is a backlog to explain.
    private var captureMetricsTask: Task<Void, Never>?

    /// Publish ownership right after the engine binds, and consume `proxymaxx-cli rule …`
    /// requests for as long as this engine serves.
    private func publishOwnershipAndBeginConsuming(engine: ProxyEngine) {
        do {
            try ProxyRegistry.write(
                ProxyRegistryEntry(
                    owner: .app,
                    pid: Int(ProcessInfo.processInfo.processIdentifier),
                    httpPort: engine.boundPort ?? port,
                    socksPort: engine.boundSocksPort
                )
            )
            registryWritten = true
        } catch {
            log("Could not record proxy ownership: \(error)")
            reportUnexpectedFailure(
                error,
                component: "ProxyKit.Registry",
                operation: "publish-ownership",
                errorCode: "proxy-registry-write-failed"
            )
        }
        guard commandConsumerTask == nil else { return }
        commandConsumerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.consumeCommandRequests()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func retractOwnership() {
        commandConsumerTask?.cancel()
        commandConsumerTask = nil
        guard registryWritten else { return }
        registryWritten = false
        ProxyRegistry.clear()
        log("Proxy ownership released")
    }

    /// Apply one CLI request against the live state, then answer the waiting CLI.
    /// Selectors mirror the CLI's: id, then name, then URL, all case-insensitive.
    /// The Reverse Proxy entries a selector names: id, then name, then upstream.
    private func matchingInletIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.inletRules.indices.filter { index in
            let rule = ruleStore.inletRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.upstreamHost.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The indices of the DNS Spoofing rules a selector names, mirroring `matchingInletIndices`.
    private func matchingDnsIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.dnsRules.indices.filter { index in
            let rule = ruleStore.dnsRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.host.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    private func consumeCommandRequests() {
        for (url, message) in CommandIPC.pendingMessages() {
            let result = applyCommandMessage(message)
            try? CommandIPC.respond(result)
            try? FileManager.default.removeItem(at: url)
            log("CLI command \(message.op.rawValue) → \(result.ok ? "ok" : "error: \(result.error ?? "")")")
        }
        applyRules()
    }

    private func applyCommandMessage(_ message: CommandIPC.Message) -> CommandIPC.Result {
        func fail(_ reason: String) -> CommandIPC.Result {
            CommandIPC.Result(id: message.id, ok: false, error: reason)
        }
        func matchingIndices() -> [Int] {
            ruleStore.mapLocalRules.indices.filter { index in
                let rule = ruleStore.mapLocalRules[index]
                if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
                if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
                if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
                return false
            }
        }

        switch message.op {
        case .add:
            // A rule carried in `inletRule` belongs to the Reverse Proxy entries.
            if let rule = message.inletRule, message.tool == "reverse-proxy" {
                guard InletMatcher.conflict(port: rule.localPort, in: ruleStore.inletRules, excluding: rule.id) == nil else {
                    return fail("local port \(rule.localPort) is already used by another entry")
                }
                ruleStore.addInletRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, inletRule: rule)
            }
            // A rule carried in `dnsRule` belongs to the DNS Spoofing list.
            if let rule = message.dnsRule, message.tool == "dns-spoofing" {
                ruleStore.addDnsRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, dnsRule: rule)
            }
            // A rule carried in `scriptRule` belongs to the Scripting list.
            if let rule = message.scriptRule, message.tool == "scripting" {
                ruleStore.addScriptRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, scriptRule: rule)
            }
            // A rule carried in `breakpointRule` belongs to the Breakpoint list.
            if let rule = message.breakpointRule, message.tool == "breakpoint" {
                ruleStore.addBreakpointRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, breakpointRule: rule)
            }
            // A rule carried in `webSocketRule` belongs to the WebSocket rule list.
            if let rule = message.webSocketRule, message.tool == "websocket" {
                ruleStore.addWebSocketRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, webSocketRule: rule)
            }
            // A rule carried in `mapRemoteRule` belongs to the Map Remote list.
            if let rule = message.mapRemoteRule, message.tool == "map-remote" {
                ruleStore.addMapRemoteRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, mapRemoteRule: rule)
            }
            // A rule carried in `throttlingRule` belongs to the Network Throttling list.
            if let rule = message.throttlingRule, message.tool == "throttling" {
                ruleStore.addThrottlingRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, throttlingRule: rule)
            }
            // A rule carried in `blockRule` belongs to whichever list `tool` names.
            if let blockRule = message.blockRule, let list = blockList(message.tool) {
                ruleStore.addBlockRule(blockRule, to: list)
                return CommandIPC.Result(id: message.id, ok: true, blockRule: blockRule)
            }
            let rule = message.rule ?? MapLocalRule(url: "")
            guard !rule.url.isEmpty else { return fail("the request carried no rule") }
            ruleStore.addMapLocalRule(rule)
            return CommandIPC.Result(id: message.id, ok: true, rule: rule)
        case .update:
            if let rule = message.inletRule, message.tool == "reverse-proxy" {
                guard ruleStore.inletRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no entry with id \(rule.id.uuidString)")
                }
                guard InletMatcher.conflict(port: rule.localPort, in: ruleStore.inletRules, excluding: rule.id) == nil else {
                    return fail("local port \(rule.localPort) is already used by another entry")
                }
                ruleStore.updateInletRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, inletRule: rule)
            }
            if let rule = message.dnsRule, message.tool == "dns-spoofing" {
                guard ruleStore.dnsRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateDnsRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, dnsRule: rule)
            }
            if let rule = message.scriptRule, message.tool == "scripting" {
                guard ruleStore.scriptRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateScriptRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, scriptRule: rule)
            }
            if let rule = message.breakpointRule, message.tool == "breakpoint" {
                guard ruleStore.breakpointRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateBreakpointRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, breakpointRule: rule)
            }
            if let rule = message.webSocketRule, message.tool == "websocket" {
                guard ruleStore.webSocketRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateWebSocketRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, webSocketRule: rule)
            }
            if let rule = message.mapRemoteRule, message.tool == "map-remote" {
                guard ruleStore.mapRemoteRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateMapRemoteRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, mapRemoteRule: rule)
            }
            if let rule = message.throttlingRule, message.tool == "throttling" {
                guard ruleStore.throttlingRules.contains(where: { $0.id == rule.id }) else {
                    return fail("no rule with id \(rule.id.uuidString)")
                }
                ruleStore.updateThrottlingRule(rule)
                return CommandIPC.Result(id: message.id, ok: true, throttlingRule: rule)
            }
            if let blockRule = message.blockRule, let list = blockList(message.tool) {
                guard ruleStore.blockRules(list).contains(where: { $0.id == blockRule.id }) else {
                    return fail("no rule with id \(blockRule.id.uuidString)")
                }
                ruleStore.updateBlockRule(blockRule, in: list)
                return CommandIPC.Result(id: message.id, ok: true, blockRule: blockRule)
            }
            guard let rule = message.rule, !rule.url.isEmpty else { return fail("the request carried no rule") }
            guard ruleStore.mapLocalRules.contains(where: { $0.id == rule.id }) else {
                return fail("no rule with id \(rule.id.uuidString)")
            }
            ruleStore.updateMapLocalRule(rule)
            return CommandIPC.Result(id: message.id, ok: true, rule: rule)
        case .remove:
            if message.tool == "reverse-proxy" {
                let ids = Set(matchingInletIndices(message).map { ruleStore.inletRules[$0].id })
                guard !ids.isEmpty else { return fail("no entry matches the selector") }
                ruleStore.removeInletRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "dns-spoofing" {
                let ids = Set(matchingDnsIndices(message).map { ruleStore.dnsRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeDnsRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "scripting" {
                let ids = Set(matchingScriptIndices(message).map { ruleStore.scriptRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeScriptRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "breakpoint" {
                let ids = Set(matchingBreakpointIndices(message).map { ruleStore.breakpointRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeBreakpointRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "websocket" {
                let ids = Set(matchingWebSocketIndices(message).map { ruleStore.webSocketRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeWebSocketRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "map-remote" {
                let ids = Set(matchingMapRemoteIndices(message).map { ruleStore.mapRemoteRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeMapRemoteRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "throttling" {
                let ids = Set(matchingThrottlingIndices(message).map { ruleStore.throttlingRules[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeThrottlingRules(ids: ids)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if let list = blockList(message.tool) {
                let ids = Set(matchingBlockIndices(message, in: list).map { ruleStore.blockRules(list)[$0].id })
                guard !ids.isEmpty else { return fail("no rule matches the selector") }
                ruleStore.removeBlockRules(ids: ids, from: list)
                return CommandIPC.Result(id: message.id, ok: true)
            }
            let ids = Set(matchingIndices().map { ruleStore.mapLocalRules[$0].id })
            guard !ids.isEmpty else { return fail("no rule matches the selector") }
            ruleStore.removeMapLocalRules(ids: ids)
            return CommandIPC.Result(id: message.id, ok: true)
        case .enable, .disable:
            let enabled = message.op == .enable
            if message.tool == "reverse-proxy" {
                let indices = matchingInletIndices(message)
                guard !indices.isEmpty else { return fail("no entry matches the selector") }
                for index in indices {
                    var rule = ruleStore.inletRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateInletRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "dns-spoofing" {
                let indices = matchingDnsIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.dnsRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateDnsRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "scripting" {
                let indices = matchingScriptIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.scriptRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateScriptRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "breakpoint" {
                let indices = matchingBreakpointIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.breakpointRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateBreakpointRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "websocket" {
                let indices = matchingWebSocketIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.webSocketRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateWebSocketRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "map-remote" {
                let indices = matchingMapRemoteIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.mapRemoteRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateMapRemoteRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if message.tool == "throttling" {
                let indices = matchingThrottlingIndices(message)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.throttlingRules[index]
                    rule.isEnabled = enabled
                    ruleStore.updateThrottlingRule(rule)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            if let list = blockList(message.tool) {
                let indices = matchingBlockIndices(message, in: list)
                guard !indices.isEmpty else { return fail("no rule matches the selector") }
                for index in indices {
                    var rule = ruleStore.blockRules(list)[index]
                    rule.isEnabled = enabled
                    ruleStore.updateBlockRule(rule, in: list)
                }
                return CommandIPC.Result(id: message.id, ok: true)
            }
            let indices = matchingIndices()
            guard !indices.isEmpty else { return fail("no rule matches the selector") }
            for index in indices {
                var rule = ruleStore.mapLocalRules[index]
                rule.isEnabled = enabled
                ruleStore.updateMapLocalRule(rule)
            }
            return CommandIPC.Result(id: message.id, ok: true)
        case .move:
            guard let by = message.by, by != 0,
                  let targetID = message.targetID, let id = UUID(uuidString: targetID)
            else { return fail("move needs an id and a non-zero --by") }
            ruleStore.moveMapLocalRule(id: id, by: by)
            return CommandIPC.Result(id: message.id, ok: true)
        case .clear:
            ruleStore.clearMapLocalRules()
            return CommandIPC.Result(id: message.id, ok: true)
        case .setToolEnabled:
            guard let tool = message.tool, let enabled = message.enabled else {
                return fail("setToolEnabled needs a tool and an enabled flag")
            }
            switch tool {
            case "map-local":
                ruleStore.isMapLocalEnabled = enabled
            case "ssl-proxying":
                ruleStore.isSSLProxyingEnabled = enabled
            case "block-list":
                ruleStore.isBlockListEnabled = enabled
            case "allow-list":
                ruleStore.isAllowListEnabled = enabled
            case "map-remote":
                ruleStore.isMapRemoteEnabled = enabled
            case "reverse-proxy":
                ruleStore.isInletEnabled = enabled
            case "dns-spoofing":
                ruleStore.isDnsSpoofingEnabled = enabled
            case "throttling":
                ruleStore.isThrottlingEnabled = enabled
            case "scripting":
                ruleStore.isScriptingEnabled = enabled
            case "breakpoint":
                ruleStore.isBreakpointEnabled = enabled
            case "websocket":
                ruleStore.isWebSocketScriptingEnabled = enabled
            default:
                return fail("this build has no tool named '\(tool)'")
            }
            return CommandIPC.Result(id: message.id, ok: true)
        case .setSSLProxying:
            guard let list = message.list, let pattern = message.pattern, let add = message.add, !pattern.isEmpty else {
                return fail("setSSLProxying needs a list, a pattern and an add flag")
            }
            var policy = ruleStore.sslProxyingPolicy
            switch list {
            case "include":
                policy.include.removeAll { $0 == pattern }
                if add { policy.include.append(pattern) }
            case "exclude":
                policy.exclude.removeAll { $0 == pattern }
                if add { policy.exclude.append(pattern) }
            default:
                return fail("list must be include or exclude")
            }
            ruleStore.sslProxyingPolicy = policy
            return CommandIPC.Result(id: message.id, ok: true)
        case .clearSession:
            flowStore.clear()
            return CommandIPC.Result(id: message.id, ok: true)
        case .importBundle, .exportBundle, .activateBundle, .deactivateBundle, .removeBundle:
            do {
                switch message.op {
                case .importBundle:
                    guard let path = message.archivePath else { return fail("bundle import needs a ZIP path") }
                    let bundle = try ruleStore.importMapLocalBundle(
                        from: URL(fileURLWithPath: path), activate: message.enabled ?? false
                    )
                    return CommandIPC.Result(id: message.id, ok: true, bundle: bundle)
                case .exportBundle:
                    guard let path = message.archivePath else { return fail("bundle export needs an output ZIP path") }
                    let output = URL(fileURLWithPath: path)
                    if message.targetID != nil || message.targetName != nil {
                        let bundle = try matchingBundle(message)
                        try ruleStore.exportMapLocalBundle(id: bundle.id, to: output)
                    } else {
                        guard let name = message.bundleName else { return fail("bundle export needs a name") }
                        try ruleStore.exportMapLocalRules(ids: message.ruleIDs.map(Set.init), name: name, to: output)
                    }
                    return CommandIPC.Result(id: message.id, ok: true)
                case .activateBundle:
                    let bundle = try matchingBundle(message)
                    let applied = try ruleStore.activateMapLocalBundle(id: bundle.id)
                    return CommandIPC.Result(id: message.id, ok: true, applied: applied)
                case .deactivateBundle:
                    let bundle = try matchingBundle(message)
                    let applied = try ruleStore.deactivateMapLocalBundle(id: bundle.id)
                    return CommandIPC.Result(id: message.id, ok: true, applied: applied)
                case .removeBundle:
                    let bundle = try matchingBundle(message)
                    try ruleStore.removeMapLocalBundle(id: bundle.id)
                    return CommandIPC.Result(id: message.id, ok: true)
                default:
                    return fail("unsupported bundle operation")
                }
            } catch {
                return fail(error.localizedDescription)
            }
        case .listBundles:
            // The CLI's `block-list`/`allow-list`/`map-remote list` asks for its own rules
            // through this operation, naming the tool in `tool`; everything else wants
            // Map Local.
            if message.tool == "dns-spoofing" {
                return CommandIPC.Result(id: message.id, ok: true, dnsRules: ruleStore.dnsRules)
            }
            if message.tool == "map-remote" {
                return CommandIPC.Result(id: message.id, ok: true, mapRemoteRules: ruleStore.mapRemoteRules)
            }
            if message.tool == "reverse-proxy" {
                return CommandIPC.Result(id: message.id, ok: true, inletRules: ruleStore.inletRules)
            }
            if message.tool == "throttling" {
                return CommandIPC.Result(
                    id: message.id, ok: true,
                    throttlingRules: ruleStore.throttlingRules,
                    isThrottlingEnabled: ruleStore.isThrottlingEnabled
                )
            }
            if message.tool == "scripting" {
                return CommandIPC.Result(id: message.id, ok: true, scriptRules: ruleStore.scriptRules)
            }
            if message.tool == "breakpoint" {
                return CommandIPC.Result(
                    id: message.id, ok: true,
                    breakpointRules: ruleStore.breakpointRules,
                    isBreakpointEnabled: ruleStore.isBreakpointEnabled
                )
            }
            if message.tool == "websocket" {
                return CommandIPC.Result(
                    id: message.id, ok: true,
                    webSocketRules: ruleStore.webSocketRules,
                    isWebSocketScriptingEnabled: ruleStore.isWebSocketScriptingEnabled
                )
            }
            if let list = blockList(message.tool) {
                return CommandIPC.Result(id: message.id, ok: true, blockRules: ruleStore.blockRules(list))
            }
            return CommandIPC.Result(
                id: message.id, ok: true,
                bundles: ruleStore.mapLocalBundles, rules: ruleStore.mapLocalRules,
                isMapLocalEnabled: ruleStore.isMapLocalEnabled
            )
        case .breakpointList:
            return CommandIPC.Result(
                id: message.id, ok: true,
                breakpointPauses: engine?.breakpoints.pendingSnapshots() ?? []
            )
        case .breakpointGet:
            guard let targetID = message.targetID, let id = UUID(uuidString: targetID) else {
                return fail("breakpointGet needs a valid targetID")
            }
            guard let snapshot = engine?.breakpoints.snapshot(id: id) else {
                return fail("no paused exchange with id \(targetID)")
            }
            return CommandIPC.Result(id: message.id, ok: true, breakpointPause: snapshot)
        case .breakpointResume:
            guard let targetID = message.targetID, let id = UUID(uuidString: targetID) else {
                return fail("breakpointResume needs a valid targetID")
            }
            guard let engine,
                  engine.breakpoints.resume(id: id, editedRequest: message.editedRequest, editedResponse: message.editedResponse)
            else {
                return fail("no paused exchange with id \(targetID)")
            }
            return CommandIPC.Result(id: message.id, ok: true)
        case .breakpointRespond:
            guard let targetID = message.targetID, let id = UUID(uuidString: targetID),
                  let response = message.editedResponse
            else {
                return fail("breakpointRespond needs a valid targetID and response")
            }
            guard let engine, engine.breakpoints.respond(id: id, with: response) else {
                return fail("no paused exchange with id \(targetID)")
            }
            return CommandIPC.Result(id: message.id, ok: true)
        case .breakpointAbort:
            guard let targetID = message.targetID, let id = UUID(uuidString: targetID) else {
                return fail("breakpointAbort needs a valid targetID")
            }
            guard let engine, engine.breakpoints.abort(id: id) else {
                return fail("no paused exchange with id \(targetID)")
            }
            return CommandIPC.Result(id: message.id, ok: true)
        case .webSocketList:
            guard let engine else { return fail("the proxy engine is not running") }
            return CommandIPC.Result(id: message.id, ok: true, webSockets: engine.liveWebSocketConnections())
        case .webSocketPush:
            guard let engine else { return fail("the proxy engine is not running") }
            guard let targetID = message.targetID, let flowID = UUID(uuidString: targetID) else {
                return fail("webSocketPush needs a valid flow id")
            }
            guard let side = message.frameDirection,
                  let direction = WebSocketMessage.Direction.fromSide(side) else {
                return fail("webSocketPush needs --direction client or server")
            }
            guard let opcode = message.frameOpcode else {
                return fail("webSocketPush needs --opcode")
            }
            guard let encoded = message.framePayload, let payload = Data(base64Encoded: encoded) else {
                return fail("webSocketPush needs a base64 frame payload")
            }
            do {
                let receipt = try engine.pushWebSocketFrame(
                    flowID: flowID, direction: direction, opcode: opcode, payload: payload
                )
                log("WebSocket push: \(receipt.opcode) \(receipt.bytes) B \(receipt.direction.rawValue) → flow \(flowID.uuidString)")
                return CommandIPC.Result(id: message.id, ok: true, webSocketReceipt: receipt)
            } catch {
                return fail(error.localizedDescription)
            }
        }
    }

    /// Push a frame into a live WebSocket connection, addressed by the flow id of its
    /// handshake. Returns nil on success, or the reason it was refused.
    func pushWebSocketFrame(
        flowID: UUID,
        direction: WebSocketMessage.Direction,
        opcode: String,
        payload: Data
    ) -> String? {
        guard let engine else { return "the proxy engine is not running in this app" }
        do {
            let receipt = try engine.pushWebSocketFrame(
                flowID: flowID, direction: direction, opcode: opcode, payload: payload
            )
            log("WebSocket push: \(receipt.opcode) \(receipt.bytes) B \(receipt.direction.rawValue) → flow \(flowID.uuidString)")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func matchingBreakpointIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.breakpointRules.indices.filter { index in
            let rule = ruleStore.breakpointRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The indices of the WebSocket rules a selector names, mirroring `matchingIndices`.
    private func matchingWebSocketIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.webSocketRules.indices.filter { index in
            let rule = ruleStore.webSocketRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The Allow/Block list a `tool` names, or nil when the operation is a Map Local one.
    private func blockList(_ tool: String?) -> RuleStore.RuleList? {
        switch tool {
        case "block-list": return .block
        case "allow-list": return .allow
        default: return nil
        }
    }

    /// The indices of the Map Remote rules a selector names, mirroring `matchingIndices`.
    private func matchingMapRemoteIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.mapRemoteRules.indices.filter { index in
            let rule = ruleStore.mapRemoteRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The indices of the Network Throttling rules a selector names, mirroring
    /// `matchingMapRemoteIndices`.
    private func matchingThrottlingIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.throttlingRules.indices.filter { index in
            let rule = ruleStore.throttlingRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The indices of the Scripting rules a selector names, mirroring `matchingIndices`.
    private func matchingScriptIndices(_ message: CommandIPC.Message) -> [Int] {
        ruleStore.scriptRules.indices.filter { index in
            let rule = ruleStore.scriptRules[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    /// The indices of the Allow/Block rules a selector names, mirroring `matchingIndices`.
    private func matchingBlockIndices(_ message: CommandIPC.Message, in list: RuleStore.RuleList) -> [Int] {
        ruleStore.blockRules(list).indices.filter { index in
            let rule = ruleStore.blockRules(list)[index]
            if let targetID = message.targetID, let id = UUID(uuidString: targetID), rule.id == id { return true }
            if let name = message.targetName, rule.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            if let url = message.targetURL, rule.url.caseInsensitiveCompare(url) == .orderedSame { return true }
            return false
        }
    }

    private func matchingBundle(_ message: CommandIPC.Message) throws -> MapLocalBundle {
        try MapLocalBundleState.resolve(message.targetID ?? message.targetName ?? "", in: ruleStore.currentRuleFile())
    }

    /// Poll the ownership file while this window is idle so the user sees CLI serve
    /// start and stop, the same way ProxyMaxx notices its own companion tools.
    func beginExternalOwnerWatch() {
        guard externalWatchTask == nil else { return }
        externalWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshExternalOwner()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Ingestion & Control Events

    private func enqueueStateChange(running: Bool, port: Int) {
        controlLock.lock()
        pendingStateChange = (running, port)
        controlLock.unlock()
        Task { @MainActor [weak self] in
            self?.applyPendingStateChange()
        }
    }

    private func applyPendingStateChange() {
        controlLock.lock()
        let state = pendingStateChange
        pendingStateChange = nil
        controlLock.unlock()
        guard let state else { return }
        if self.isRunning != state.running { self.isRunning = state.running }
        if self.port != state.port { self.port = state.port }
    }

    private func enqueueDiagnostic(_ message: String) {
        controlLock.lock()
        if pendingDiagnostics.count < 500 {
            pendingDiagnostics.append(message)
        }
        controlLock.unlock()
    }

    private func startIngestDrainLoop() {
        guard ingestDrainTask == nil else { return }
        ingestDrainTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.drainIngestBuffer()
                self.flushDiagnostics()
            }
        }
    }

    private func stopIngestDrainLoop() {
        ingestDrainTask?.cancel()
        ingestDrainTask = nil
    }

    private func drainIngestBuffer(maxBatch: Int = 500) {
        let batch = ingestBuffer.drain(maxCount: maxBatch)
        guard !batch.flows.isEmpty else { return }

        for flow in batch.flows {
            let peer = flow.clientAddress.flatMap(Flow.remotePeer(of:))
            if flow.connectedDevice == nil, flow.clientApp == nil, let peer,
               let device = Self.matchDevice(peer) {
                DeviceAttribution.record(device, for: flow.id)
            }
            if flow.connectedDevice == nil, let peer, Flow.isLoopback(peer),
               let device = Self.emulatorRelayDevice() {
                DeviceAttribution.record(device, for: flow.id)
            }
        }

        CaptureMetrics.shared.interval(CaptureSignposts.ingestUpsert) {
            flowStore.upsert(batch.flows)
        }

        Task {
            await persistence.persist(batch.flows)
        }

        CaptureMetrics.shared.recordPersistenceWrites(batch.flows.count)
        CaptureMetrics.shared.recordSnapshotHandled(count: batch.snapshotCount, flowCount: flowStore.flows.count)
    }

    private func flushIngestBuffer() {
        while !ingestBuffer.isEmpty {
            drainIngestBuffer(maxBatch: 500)
        }
    }

    private func flushDiagnostics() {
        controlLock.lock()
        guard !pendingDiagnostics.isEmpty else {
            controlLock.unlock()
            return
        }
        let batch = pendingDiagnostics
        pendingDiagnostics.removeAll(keepingCapacity: true)
        controlLock.unlock()

        let visibleBatch = batch.suffix(20)
        let now = Self.timeFormatter.string(from: Date())
        var newLines: [String] = []
        newLines.reserveCapacity(visibleBatch.count)
        for msg in visibleBatch {
            newLines.append("[\(now)] \(msg)")
        }
        for msg in batch {
            LogKit.record(msg, component: "Proxy")
        }

        var updated = activityLog
        updated.append(contentsOf: newLines)
        if updated.count > 500 {
            updated.removeFirst(updated.count - 500)
        }
        activityLog = updated
    }

    /// Stop the reporter on a clean exit so the SDK can flush what it already has.
    /// The consent preference is left alone; it is only the live session ending.
    func shutdownCrashReportingBeforeExit() {
        crashReporting.disable()
    }

    /// Report only an unexpected failure. Reaches Sentry when consent is on, the DSN is
    /// configured, and `EventSanitizer` allows the event through.
    private func reportUnexpectedFailure(
        _ error: Error,
        component: String,
        operation: String,
        errorCode: String? = nil
    ) {
        crashReporting.capture(
            error: error,
            context: DiagnosticContext(
                component: component,
                operation: operation,
                errorCode: errorCode
            )
        )
    }

    private func log(_ message: String) {
        recordActivity(message)
        LogKit.record(message, component: "App")
    }

    private func recordActivity(_ message: String) {
        let stamped = "[\(Self.timeFormatter.string(from: Date()))] \(message)"
        var updated = activityLog
        updated.append(stamped)
        if updated.count > 500 {
            updated.removeFirst(updated.count - 500)
        }
        activityLog = updated
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
