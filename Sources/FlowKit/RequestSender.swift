import Foundation

/// How an outbound request leaves the machine.
public struct RequestSenderConfiguration: Sendable {
    public enum Route: String, Codable, Sendable {
        /// Straight to the origin, regardless of the system proxy or the engine's state.
        case direct
        /// Through the local proxy, so Map Local, Map Remote, the Allow/Block lists and
        /// capture all apply to the request exactly as they do to traffic from a client.
        case viaProxy
    }

    public var route: Route
    public var proxyHost: String
    public var proxyPort: Int
    /// 0 means no timeout.
    public var timeout: TimeInterval
    /// On by default, as `URLSession` is; Compose exposes the switch.
    public var followRedirects: Bool

    public init(
        route: Route = .direct,
        proxyHost: String = "127.0.0.1",
        proxyPort: Int = 9090,
        timeout: TimeInterval = 60,
        followRedirects: Bool = true
    ) {
        self.route = route
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.timeout = timeout
        self.followRedirects = followRedirects
    }

    /// The session settings this route needs. An empty `connectionProxyDictionary` is
    /// what keeps `direct` direct: URLSession otherwise inherits the system proxy, and
    /// a user debugging with the system proxy on would send the compose request through
    /// it without asking.
    public func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // 0 means "no timeout", but URLSession reads 0 as a very short deadline, so the
        // sentinel maps to its own long default instead.
        let hasDeadline = timeout > 0
        configuration.timeoutIntervalForRequest = hasDeadline ? timeout : 60 * 60 * 24 * 365
        configuration.timeoutIntervalForResource = hasDeadline ? timeout : 60 * 60 * 24 * 365
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        switch route {
        case .direct:
            configuration.connectionProxyDictionary = [:]
        case .viaProxy:
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": proxyHost,
                "HTTPPort": proxyPort,
                "HTTPSEnable": 1,
                "HTTPSProxy": proxyHost,
                "HTTPSPort": proxyPort,
                "ExceptionsList": []
            ]
        }
        return configuration
    }
}

/// Sends a composed request and returns the exchange as an ordinary `Flow`.
///
/// No proxy-pipeline work: `URLSession` dials, and the result is assembled in the same
/// shape the capture produces so `FlowDetailView` renders it unchanged. Compose never
/// writes the flow into `FlowStore`; the value is local to the caller.
public enum RequestSender {
    /// Never throws to the caller: a transport failure comes back as a `Flow` with
    /// `error` set and no response, which is exactly what the inspector already renders
    /// for a failed capture.
    public static func send(
        _ request: HTTPRequest,
        configuration: RequestSenderConfiguration = .init()
    ) async -> Flow {
        let session = URLSession(
            configuration: configuration.sessionConfiguration(),
            delegate: RedirectPolicy(following: configuration.followRedirects),
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        return await send(request, session: session)
    }

    /// Stops at the first `3xx` when the user turned follow-redirects off.
    ///
    /// `URLSessionConfiguration` has no switch for this, so the decision has to come from
    /// a delegate. Returning nil hands back the redirect response itself, which is what
    /// someone inspecting a `302` wants to see.
    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        let following: Bool
        init(following: Bool) { self.following = following }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(following ? request : nil)
        }
    }

    /// The session is a parameter so tests can stub transport with a `URLProtocol`.
    static func send(_ request: HTTPRequest, session: URLSession) async -> Flow {
        var timing = FlowTiming(start: Date())
        guard let url = request.url else {
            return Flow(request: request, timing: timing, error: "The URL could not be parsed.")
        }

        let outcome = await perform(makeURLRequest(request, url: url), session: session, timing: &timing)
        timing.end = Date()

        switch outcome {
        case .failure(let error):
            return Flow(
                request: request,
                timing: timing,
                isIntercepted: request.isHTTPS,
                error: Self.message(for: error)
            )
        case .success(let (data, response)):
            return assemble(request: request, data: data, response: response, timing: timing)
        }
    }

    private static func makeURLRequest(_ request: HTTPRequest, url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        for header in request.headers.entries where !ownsHeader(header.name) {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if request.method != "GET", request.method != "HEAD" {
            urlRequest.httpBody = request.body
        }
        return urlRequest
    }

    private static func perform(
        _ urlRequest: URLRequest,
        session: URLSession,
        timing: inout FlowTiming
    ) async -> Result<(Data, URLResponse), Error> {
        await withCheckedContinuation { continuation in
            let task = session.dataTask(with: urlRequest) { data, response, error in
                if let error {
                    continuation.resume(returning: .failure(error))
                } else if let response {
                    continuation.resume(returning: .success((data ?? Data(), response)))
                } else {
                    continuation.resume(returning: .failure(URLError(.badServerResponse)))
                }
            }
            timing.requestSent = Date()
            task.resume()
        }
    }

    private static func assemble(
        request: HTTPRequest,
        data: Data,
        response: URLResponse,
        timing: FlowTiming
    ) -> Flow {
        guard let http = response as? HTTPURLResponse else {
            return Flow(
                request: request,
                timing: timing,
                isIntercepted: request.isHTTPS,
                error: "The server returned a non-HTTP response."
            )
        }
        var timing = timing
        // URLSession does not expose the response-head moment; the callback carries
        // it, so the first byte is dated from completion of the head we already have.
        timing.responseStarted = timing.end
        var headers = HTTPHeaders()
        for (name, value) in http.allHeaderFields {
            let name = String(describing: name)
            // URLSession inflated the body, so the coding headers would make the
            // inspector inflate a second time, and the old length is now a lie.
            switch name.lowercased() {
            case "content-encoding", "transfer-encoding", "content-length": continue
            default: headers.add(name: name, value: String(describing: value))
            }
        }
        headers.add(name: "Content-Length", value: "\(data.count)")
        return Flow(
            request: request,
            response: HTTPResponse(
                statusCode: http.statusCode,
                // URLSession does not expose the negotiated version; the inspector's
                // header is informational, so the HTTP/1.1 default is recorded.
                httpVersion: "HTTP/1.1",
                headers: headers,
                body: data
            ),
            timing: timing,
            isIntercepted: request.isHTTPS
        )
    }

    /// URLSession computes these itself, and a user-typed value would either be ignored
    /// or break framing.
    private static func ownsHeader(_ name: String) -> Bool {
        switch name.lowercased() {
        case "content-length", "host", "connection", "proxy-connection": return true
        default: return false
        }
    }

    private static func message(for error: Error) -> String {
        let description = error.localizedDescription
        return description.isEmpty ? "Send failed." : "Send failed: \(description)"
    }
}
