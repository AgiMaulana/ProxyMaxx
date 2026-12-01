import SwiftUI
import FlowKit
import RuleKit

/// The Compose window: type a request, send it, read the answer in the capture inspector.
///
/// A sheet on `MainView` like every other tool. No relay path: `URLSession` dials and the
/// result is an ordinary `Flow`, so `FlowDetailView` renders it with no changes.
struct ComposeView: View {
    @ObservedObject var store: ComposeStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var composer: ComposeModel

    @State private var selection: UUID?
    @State private var showSavePrompt = false
    @State private var saveName = ""
    @State private var pendingDelete: ComposeRequest?

    init(model: AppModel, store: ComposeStore, seed: Flow? = nil) {
        self.store = store
        _composer = StateObject(wrappedValue: ComposeModel(model: model, seed: seed))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            HSplitView {
                savedList
                editor
            }
            Divider()
            footer
        }
        .frame(width: 980, height: 720)
        .onAppear {
            // A CLI write is picked up here rather than requiring a relaunch.
            store.reloadFromDisk()
        }
        .alert("compose.saveTitle", isPresented: $showSavePrompt) {
            TextField("compose.namePlaceholder", text: $saveName)
            Button("common.cancel", role: .cancel) {}
            Button("common.save") { composer.save(to: store, name: saveName) }
        } message: {
            Text("compose.saveHelp")
        }
        .alert(
            "compose.deleteTitle",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )
        ) {
            Button("common.cancel", role: .cancel) { pendingDelete = nil }
            Button("common.delete", role: .destructive) {
                if let request = pendingDelete {
                    store.remove(id: request.id)
                    if selection == request.id { selection = nil }
                }
                pendingDelete = nil
            }
        } message: {
            Text(pendingDelete?.displayName ?? "")
        }
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 10) {
            Label("compose.title", systemImage: "paperplane")
                .font(.title3).bold()
            TextField("compose.namePlaceholder", text: $composer.draft.name)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
            Menu("compose.template") {
                ForEach(ComposeTemplate.allCases) { template in
                    Button(template.title) { composer.apply(template) }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer()
            Button("common.done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    private var savedList: some View {
        VSplitView {
            savedRequestsList
            historyList
        }
        .frame(minWidth: 190, idealWidth: 220)
    }

    private var savedRequestsList: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(store.requests) { request in
                    Text(request.displayName)
                        .lineLimit(1)
                        .tag(request.id)
                        .contextMenu {
                            Button("compose.load") { composer.load(request) }
                            Button("common.duplicate") { duplicate(request) }
                            Divider()
                            Button("common.delete", role: .destructive) { pendingDelete = request }
                        }
                }
            }
            .overlay {
                if store.requests.isEmpty {
                    Text("compose.emptyCollection")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(16)
                }
            }
            .onChange(of: selection) { _, id in
                guard let request = store.requests.first(where: { $0.id == id }) else { return }
                composer.load(request)
            }
            // ⌘⌫ on the selected saved request, with the same confirmation as the menu.
            .background {
                Button("") {
                    guard let id = selection,
                          let request = store.requests.first(where: { $0.id == id }) else { return }
                    pendingDelete = request
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
            }
        }
    }

    /// The log of what was sent, newest first. Selecting one reopens it for editing.
    private var historyList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("compose.history").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !store.history.isEmpty {
                    Button("common.clear", action: store.clearHistory)
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.history) { entry in
                        Button {
                            composer.load(history: entry)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.summary)
                                    .lineLimit(1)
                                    .font(.caption)
                                Text(entry.sentAt, style: .time)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("compose.historyLoad") { composer.load(history: entry) }
                            Button("common.delete", role: .destructive) { store.removeHistory(id: entry.id) }
                        }
                    }
                }
            }
            .overlay {
                if store.history.isEmpty {
                    Text("compose.historyEmpty")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(8)
                }
            }
        }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    requestCard
                    HeaderEditorView(headers: $composer.draft.headers)
                    bodyCard
                    routeCard
                    resultPane
                }
                .padding(16)
            }
        }
    }

    private var requestCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: $composer.draft.method) {
                    ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(width: 110)
                TextField("compose.urlPlaceholder", text: $composer.draft.url)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    // Pasting a whole cURL command here turns it into a request.
                    .onSubmit { composer.importCURL(composer.draft.url) }
                    .onChange(of: composer.draft.url) { _, _ in composer.refreshWebSocketFlag() }
            }
            if let message = composer.validationMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Toggle("compose.followRedirects", isOn: $composer.followRedirects)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Button("compose.importCurl") {
                    composer.draft.url = ""
                    composer.importCURL(pasteboardString)
                }
                .font(.caption)
                .disabled(pasteboardString.isEmpty)
                .help("compose.importCurlHelp")
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var bodyCard: some View {
        if composer.isWebSocket {
            webSocketCard
        } else {
            httpBodyCard
        }
    }

    private var httpBodyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("compose.body")
                .font(.headline)
            MockResponseTextView(
                text: $composer.draft.body,
                isEditable: true,
                findJump: nil,
                issue: nil
            )
            .frame(minHeight: 110, maxHeight: 180)
            .cornerRadius(6)
        }
    }

    /// A live socket: connect, send frames, read what comes back.
    ///
    /// Nothing here writes to the capture; under `viaProxy` the engine records the
    /// handshake as a flow of its own.
    private var webSocketCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("compose.webSocket").font(.headline)
                Text(composer.webSocketState)
                    .font(.caption)
                    .foregroundStyle(composer.webSocketState == "open" ? .green : .secondary)
                Spacer()
                if composer.webSocketState == "open" {
                    Button("compose.disconnect") { composer.disconnectWebSocket() }
                        .font(.caption)
                } else {
                    Button("compose.connect") { composer.connectWebSocket() }
                        .font(.caption)
                        .buttonStyle(.borderedProminent)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(composer.webSocketMessages.enumerated()), id: \.offset) { _, message in
                        HStack(alignment: .top, spacing: 6) {
                            Text(message.direction == .clientToServer ? "↑" : "↓")
                                .font(.caption2)
                                .foregroundStyle(message.direction == .clientToServer ? .blue : .green)
                            Text(message.opcode)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(Self.frameText(message))
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(6)
            }
            .frame(minHeight: 120, maxHeight: 240)
            .background(Color(nsColor: .textBackgroundColor))
            .cornerRadius(6)

            HStack(spacing: 6) {
                TextField("compose.webSocketPlaceholder", text: $composer.webSocketDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { composer.sendWebSocketText() }
                Button("compose.sendFrame") { composer.sendWebSocketText() }
                    .disabled(composer.webSocketState != "open" || composer.webSocketDraft.isEmpty)
            }
        }
    }

    private static func frameText(_ message: WebSocketMessage) -> String {
        if let text = String(data: message.payload, encoding: .utf8), !text.isEmpty {
            return text
        }
        return message.payload.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private var routeCard: some View {
        HStack(spacing: 14) {
            Picker("", selection: $composer.route) {
                Text("compose.routeDirect").tag(RequestSenderConfiguration.Route.direct)
                Text("compose.routeProxy").tag(RequestSenderConfiguration.Route.viaProxy)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)
            .help("compose.routeHelp")

            Text("compose.timeout").foregroundStyle(.secondary)
            Picker("", selection: $composer.timeout) {
                Text("compose.noTimeout").tag(TimeInterval(0))
                Text("compose.timeout15").tag(TimeInterval(15))
                Text("compose.timeout30").tag(TimeInterval(30))
                Text("compose.timeout60").tag(TimeInterval(60))
            }
            .labelsHidden()
            .frame(width: 130)

            Spacer()
            if composer.isSending { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private var resultPane: some View {
        if let flow = composer.resultFlow {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("compose.result").font(.headline)
                    if composer.capturedFlowID != nil {
                        Label("compose.captured", systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                    Spacer()
                }
                FlowDetailView(flow: flow)
                    .frame(height: 340)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(6)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("compose.saveToCollection") {
                saveName = composer.draft.name
                showSavePrompt = true
            }
            .disabled(composer.draft.url.trimmingCharacters(in: .whitespaces).isEmpty)
            Spacer()
            Button("common.cancel") {
                if composer.isSending { composer.cancelSend() }
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            if composer.isWebSocket {
                Button {
                    composer.connectWebSocket()
                } label: {
                    Label("compose.connect", systemImage: "bolt.horizontal")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(composer.draft.url.trimmingCharacters(in: .whitespaces).isEmpty)
            } else {
                Button {
                    composer.send()
                } label: {
                    Label("compose.send", systemImage: "paperplane.fill")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(composer.isSending || composer.draft.url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
    }

    private func duplicate(_ request: ComposeRequest) {
        var copy = request
        copy.id = UUID()
        copy.name = request.displayName
        store.upsert(copy)
        selection = copy.id
    }

    private var pasteboardString: String {
        NSPasteboard.general.string(forType: .string) ?? ""
    }

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
}
