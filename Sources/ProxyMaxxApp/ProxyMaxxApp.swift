import SwiftUI
import AppKit
import LogKit

/// Copy shared by the Settings pane and the standard About panel, so the two cannot drift.
enum ProxyMaxxAbout {
    static let summary = L10n.string("settings.aboutText")

    static func showPanel() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 4
        let credits = NSAttributedString(
            string: summary,
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "ProxyMaxx",
            .credits: credits,
        ])
    }
}

@main
struct ProxyMaxxApp: App {
    @StateObject private var model = AppModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // `swift run` launches an unbundled binary; make sure it behaves like a real app.
        if Bundle.main.bundleIdentifier == nil {
            NSApplication.shared.setActivationPolicy(.regular)
        }
    }

    var body: some Scene {
        WindowGroup("ProxyMaxx") {
            MainView(flowStore: model.flowStore, marks: model.sidebarMarks)
                .environmentObject(model)
                .frame(minWidth: 1040, minHeight: 640)
                .onAppear { appDelegate.model = model }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) {
                Button("menu.about") { ProxyMaxxAbout.showPanel() }
                // Where the daily window and a silent balloon end: the same check Settings
                // runs, and an offer surfaces as the bottom-right balloon.
                Button("menu.checkForUpdates") {
                    model.checkForUpdatesManually()
                }
                .keyboardShortcut("u", modifiers: [.command])
            }
            CommandGroup(after: .appInfo) {
                Button("menu.reportIssue") {
                    IssueReporter.openIssuePage()
                    NSWorkspace.shared.activateFileViewerSelecting([LogKit.logFile.url])
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("menu.clearSession") { model.clearSession() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])

                Divider()

                Button("menu.mapLocal") { model.showMapLocalWindow = true }
                    .keyboardShortcut("l", modifiers: .command)

                Button("menu.blockList") { model.showBlockListWindow = true }
                    .keyboardShortcut("b", modifiers: [.command, .shift])

                Button("menu.mapRemote") { model.showMapRemoteWindow = true }
                    .keyboardShortcut("m", modifiers: [.command, .shift])

                Button("menu.reverseProxy") { model.showInletWindow = true }
                    .keyboardShortcut("p", modifiers: [.command, .shift])

                Button("menu.dnsSpoofing") { model.showDnsWindow = true }
                    .keyboardShortcut("y", modifiers: [.command, .shift])

                Button("menu.networkThrottling") { model.showThrottlingWindow = true }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("menu.scripting") { model.showScriptingWindow = true }
                    .keyboardShortcut("j", modifiers: [.command, .shift])

                Button("menu.websocketRules") { model.showWebSocketWindow = true }
                    .keyboardShortcut("w", modifiers: [.command, .shift])

                Button("menu.breakpoint") { model.showBreakpointWindow = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("menu.diff") { model.showDiffWindow = true }
                    .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("menu.compose") {
                    model.composeSeed = nil
                    model.showComposeWindow = true
                }
                .keyboardShortcut("n", modifiers: .command)

                Divider()

                Button("cert.installAndroid") {
                    model.refreshAndroidDevices()
                    model.showAndroidEmulatorGuide = true
                }
                Button("menu.androidEmulator") {
                    model.refreshAndroidDevices()
                    model.showAndroidEmulatorGuide = true
                }
                Button("menu.androidDevice") {
                    model.showAndroidDeviceGuide = true
                }

                Divider()

                Button("menu.installBrowserExtension") {
                    model.installBrowserExtension()
                }
                Button("menu.commandLineTool") {
                    model.showCommandLinePanel = true
                }
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}
