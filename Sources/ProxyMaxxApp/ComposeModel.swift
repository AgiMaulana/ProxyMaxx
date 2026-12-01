import Foundation
import SwiftUI
import FlowKit
import RuleKit

/// Orchestrates one Compose exchange: the editable draft, the send, and the result.
///
/// The window is a sheet, so this lives as long as the sheet does. Nothing here writes
/// to `FlowStore`: the result is a local `Flow` value the inspector renders, and under
/// `viaProxy` the engine's own capture is preferred over the assembled copy so the pane
/// agrees with the traffic table without adding a duplicate row.
@MainActor
final class ComposeModel: ObservableObject {
    @Published var draft: ComposeRequest
    @Published var route: RequestSenderConfiguration.Route = .direct
    @Published var timeout: TimeInterval = 60
    /// A `3xx` is shown as-is instead of being followed when this is off.
    @Published var followRedirects = true
    @Published private(set) var isSending = false
    @Published private(set) var resultFlow: Flow?
    /// The engine's flow id when the request went through the proxy and was captured.
    @Published private(set) var capturedFlowID: UUID?
    @Published private(set) var validationMessage: String?
    /// True when the draft is a WebSocket request; the body card becomes a frame editor.
    @Published private(set) var isWebSocket = false
    @Published private(set) var webSocketState: String = "idle"
    @Published private(set) var webSocketMessages: [WebSocketMessage] = []
    @Published var webSocketDraft: String = ""

    private unowned let model: AppModel
    private var sendTask: Task<Void, Never>?
    private var webSocket = ComposeWebSocketSession()
    private var webSocketPollTask: Task<Void, Never>?
    /// When the last send left, used to pick the matching capture out of the table.
    private var sendStartedAt: Date?

    init(model: AppModel, seed: Flow? = nil) {
        self.model = model
        draft = seed.map(ComposeRequest.init(flow:)) ?? ComposeRequest()
    }

    /// Parse, send, then render. A bad URL is an inline message, not a request.
    func send() {
        validationMessage = nil
        guard let request = draft.makeRequest() else {
            validationMessage = L10n.string("compose.invalidURL")
            return
        }
        // A body on a GET is silently dropped by URLSession, so say so instead of
        // letting the user wonder where it went.
        if isBodyIgnored(for: request) {
            validationMessage = L10n.string("compose.getWithBody")
        }

        sendTask?.cancel()
        isSending = true
        let startedAt = Date()
        sendStartedAt = startedAt
        let configuration = RequestSenderConfiguration(
            route: route,
            proxyPort: model.activeProxyPort,
            timeout: timeout,
            followRedirects: followRedirects
        )

        sendTask = Task { [weak self] in
            let flow = await RequestSender.send(request, configuration: configuration)
            guard let self, !Task.isCancelled else { return }
            self.isSending = false
            self.resultFlow = flow
            self.capturedFlowID = nil
            self.recordHistory(for: flow, request: request, startedAt: startedAt)
            if configuration.route == .viaProxy, flow.error == nil {
                await self.adoptCapturedFlow(for: request, sentAt: startedAt)
            }
        }
    }

    /// Every finished exchange goes into the log, whether it succeeded or not.
    private func recordHistory(for flow: Flow, request: HTTPRequest, startedAt: Date) {
        model.composeStore.record(
            ComposeHistoryEntry(
                sentAt: startedAt,
                request: draft,
                statusCode: flow.statusCode,
                error: flow.error,
                duration: flow.timing.total
            )
        )
    }

    // MARK: - Templates

    func apply(_ template: ComposeTemplate) {
        draft = template.request
        resultFlow = nil
        capturedFlowID = nil
        validationMessage = nil
        refreshWebSocketFlag()
    }

    // MARK: - WebSocket

    /// Recompute whether the draft is a WebSocket exchange. Called on every URL edit.
    func refreshWebSocketFlag() {
        let scheme = URLComponents(string: normalizedWebSocketURL)?.scheme?.lowercased()
        isWebSocket = scheme == "ws" || scheme == "wss"
    }

    private var normalizedWebSocketURL: String {
        var text = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !text.contains("://") { text = "wss://" + text }
        return text
    }

    /// Open the socket named by the draft. Returns false for a URL that is not `ws`/`wss`.
    @discardableResult
    func connectWebSocket() -> Bool {
        let configuration = RequestSenderConfiguration(
            route: route,
            proxyPort: model.activeProxyPort,
            timeout: timeout,
            followRedirects: followRedirects
        )
        let url = normalizedWebSocketURL
        webSocketMessages = []
        webSocketState = "connecting"
        Task { [weak self] in
            guard let self else { return }
            let opened = await self.webSocket.connect(url, configuration: configuration)
            if !opened {
                self.webSocketState = "closed"
                self.validationMessage = L10n.string("compose.invalidWebSocketURL")
                return
            }
            self.startWebSocketPolling()
        }
        return true
    }

    func sendWebSocketText() {
        let text = webSocketDraft
        guard !text.isEmpty else { return }
        Task { await webSocket.send(text) }
        webSocketDraft = ""
    }

    func disconnectWebSocket() {
        webSocketPollTask?.cancel()
        webSocketPollTask = nil
        Task { [weak self] in
            await self?.webSocket.disconnect()
        }
        webSocketState = "closed"
    }

    /// The session is an actor, so the view reads a published mirror refreshed on a timer.
    private func startWebSocketPolling() {
        webSocketPollTask?.cancel()
        webSocketPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let messages = await self.webSocket.messages
                let state = await self.webSocket.state
                if self.webSocketMessages != messages { self.webSocketMessages = messages }
                if self.webSocketState != state.rawValue { self.webSocketState = state.rawValue }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func cancelSend() {
        sendTask?.cancel()
        isSending = false
    }

    /// The engine records the request under `viaProxy`; prefer that flow so the pane and
    /// the table read the same bytes. Polls briefly because capture lands after the
    /// client sees the response.
    private func adoptCapturedFlow(
        for request: HTTPRequest,
        sentAt: Date
    ) async {
        let url = request.urlString
        for _ in 0..<15 {
            if let captured = model.flowStore.flows.last(where: { flow in
                flow.method.caseInsensitiveCompare(request.method) == .orderedSame
                    && flow.url == url
                    && flow.timing.start >= sentAt.addingTimeInterval(-1.5)
            }) {
                resultFlow = captured
                capturedFlowID = captured.id
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Save the draft into the collection, prompting for a name when it has none.
    func save(to store: ComposeStore, name: String) {
        var saved = draft
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.name = trimmed.isEmpty ? draft.displayName : trimmed
        draft = saved
        store.upsert(saved)
    }

    /// True when a typed body would not be sent: GET and HEAD carry none.
    private func isBodyIgnored(for request: HTTPRequest) -> Bool {
        !request.body.isEmpty && (request.method == "GET" || request.method == "HEAD")
    }

    /// Accept a pasted cURL command in the URL field.
    ///
    /// Returns true when the text was a cURL command and the draft was replaced, so the
    /// window can tell the user their paste became a request rather than a URL.
    @discardableResult
    func importCURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("curl ") || trimmed.hasPrefix("curl\t") || trimmed == "curl",
              let parsed = CURLRequestParser.request(from: trimmed)
        else { return false }
        draft = parsed
        resultFlow = nil
        capturedFlowID = nil
        validationMessage = nil
        refreshWebSocketFlag()
        return true
    }

    /// Seed the draft from a capture: replay with an edit.
    func seed(from flow: Flow) {
        draft = ComposeRequest(flow: flow)
        resultFlow = nil
        capturedFlowID = nil
        validationMessage = nil
        refreshWebSocketFlag()
    }

    /// Load a saved request back into the editor.
    func load(_ request: ComposeRequest) {
        draft = request
        resultFlow = nil
        capturedFlowID = nil
        validationMessage = nil
        refreshWebSocketFlag()
    }

    /// Reopen a logged exchange without editing it.
    func load(history entry: ComposeHistoryEntry) {
        load(entry.request)
    }
}
