import Foundation

/// A live WebSocket opened from Compose.
///
/// `URLSessionWebSocketTask` does the protocol work; this wraps it so the editor can
/// connect, send text or binary frames, and collect what arrives as the same
/// `WebSocketMessage` values the inspector already renders for a captured connection.
///
/// Compose has no relay path of its own: a WebSocket sent through the proxy is captured
/// by the engine like any other, and this local session is what a `direct` connection
/// needs to show frames at all.
public actor ComposeWebSocketSession {
    public enum State: String, Sendable {
        case idle, connecting, open, closed
    }

    public private(set) var state: State = .idle
    /// Frames in arrival order, capped so a chatty socket cannot grow without bound.
    public private(set) var messages: [WebSocketMessage] = []
    public static let messageCap = 2_000

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var receiveTask: Task<Void, Never>?

    public init() {}

    /// Connect, then start collecting frames. Returns false when the URL cannot carry a
    /// WebSocket (`ws`/`wss`).
    public func connect(_ urlString: String, configuration: RequestSenderConfiguration) -> Bool {
        guard let url = Self.webSocketURL(from: urlString) else { return false }
        close()

        state = .connecting
        let session = URLSession(
            configuration: configuration.sessionConfiguration(),
            delegate: nil,
            delegateQueue: nil
        )
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()
        state = .open
        startReceiving(task)
        return true
    }

    public func send(_ text: String) {
        guard let task else { return }
        record(WebSocketMessage(
            direction: .clientToServer, opcode: "text", isFinal: true, payload: Data(text.utf8)
        ))
        Task { try? await task.send(.string(text)) }
    }

    public func send(_ data: Data) {
        guard let task else { return }
        record(WebSocketMessage(direction: .clientToServer, opcode: "binary", isFinal: true, payload: data))
        Task { try? await task.send(.data(data)) }
    }

    public func disconnect(code: URLSessionWebSocketTask.CloseCode = .normalClosure) {
        task?.cancel(with: code, reason: nil)
        close()
    }

    private func close() {
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        state = .closed
    }

    private func startReceiving(_ task: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    await self?.recordIncoming(message)
                } catch {
                    await self?.markClosed()
                    return
                }
            }
        }
    }

    private func recordIncoming(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            let payload = Data(text.utf8)
            record(WebSocketMessage(
                direction: .serverToClient, opcode: "text", isFinal: true, payload: payload
            ))
        case .data(let data):
            record(WebSocketMessage(direction: .serverToClient, opcode: "binary", isFinal: true, payload: data))
        @unknown default:
            break
        }
    }

    private func record(_ message: WebSocketMessage) {
        messages.append(message)
        if messages.count > Self.messageCap {
            messages.removeFirst(messages.count - Self.messageCap)
        }
    }

    private func markClosed() {
        state = .closed
    }

    /// A bare `example.com/socket` means `wss://`, matching how a typed HTTP URL
    /// defaults to https.
    static func webSocketURL(from urlString: String) -> URL? {
        var text = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "wss://" + text }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = components.host, !host.isEmpty
        else { return nil }
        return components.url
    }
}
