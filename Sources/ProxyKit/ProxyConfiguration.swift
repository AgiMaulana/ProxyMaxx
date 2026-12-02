import Foundation
import FlowKit

/// Runtime configuration for the proxy engine.
public struct ProxyConfiguration: Sendable {
    /// Interface to bind. Defaults to loopback so only this machine can use it.
    public var host: String
    /// Port to listen on. 9090 matches ProxyMaxx's default.
    public var port: Int
    /// Port for the SOCKS5 listener, or nil to serve HTTP only.
    ///
    /// Android clients reach the proxy through SOCKS5 rather than the system proxy — see
    /// `SOCKS5Handler` — so the tunnel app needs this. 8989 matches ProxyMaxx's default.
    public var socksPort: Int?
    /// Whether to validate upstream server certificates. Debugging proxies
    /// typically accept invalid upstream certificates; TLS to the client is
    /// always performed with a locally-trusted leaf.
    public var verifyUpstreamCertificates: Bool
    /// Tunnel every upstream dial through this SOCKS5 hop, or nil to dial origins directly.
    ///
    /// The hop resolves the destination name, so no DNS lookup of the target happens on
    /// this machine. TLS still runs end to end with the origin: the hop only carries bytes.
    public var upstreamSOCKS: UpstreamSOCKS5?
    /// Requests with bodies larger than this are rejected.
    public var maxRequestBodyBytes: Int
    /// Maximum body bytes captured for a request before truncating capture.
    public var maxCapturedRequestBodyBytes: Int
    /// Maximum body bytes captured for a regular response before truncating capture.
    public var maxCapturedResponseBodyBytes: Int
    /// Maximum body bytes captured for a streaming response (e.g. MJPEG, SSE, long-lived media).
    public var streamingBodyCaptureBytes: Int
    /// Maximum captured live response body bytes after which body-driven throttled snapshots stop emitting until completion.
    public var liveBodyEmitBytes: Int
    /// Time allowed to establish an upstream connection.
    public var connectTimeoutSeconds: Int
    /// Time allowed for an upstream response to complete.
    public var requestTimeoutSeconds: Int
    /// Decode HTTP/2 into per-stream flows: intercepted tunnels negotiated over ALPN
    /// (#82), and — since #99 — plaintext tunnels whose client opens with the RFC 7540
    /// §3.5 prior-knowledge preface (h2c through CONNECT or SOCKS5). Default on since
    /// the Phase 5 rollout (#84): the hardening gates (edge frames, caps parity, emit
    /// budgets, browser interop) passed with the decode path live. Explicitly turning
    /// it off restores verbatim relaying everywhere: h2 tunnels are captured only as
    /// connection-level flows with opaque bodies, and h2c tunnels are relayed
    /// opaquely with no capture at all, exactly as before the feature existed.
    public var http2DecodingEnabled: Bool
    /// Serve HTTP/2 to clients that connect directly to the listener speaking the
    /// h2c prior-knowledge preface (#98) — the proxy as an H2 server on the direct leg,
    /// with `:authority` routing, per-stream upstream forwarding, and CONNECT over h2.
    ///
    /// Default off: the deferred decision recorded on #83/#98 stands, because no client
    /// is known to refuse HTTP/1.1 toward proxies. Even when on, HTTP/1.1 stays the
    /// per-connection fallback: the listener sniffs the connection preface, and a client
    /// that does not send it keeps the HTTP/1.1 path byte-for-byte.
    public var http2ClientLegEnabled: Bool

    public init(
        host: String = "127.0.0.1",
        port: Int = 9090,
        socksPort: Int? = 8989,
        verifyUpstreamCertificates: Bool = false,
        upstreamSOCKS: UpstreamSOCKS5? = nil,
        maxRequestBodyBytes: Int = 64 * 1024 * 1024,
        maxCapturedRequestBodyBytes: Int = 8 * 1024 * 1024,
        maxCapturedResponseBodyBytes: Int = 8 * 1024 * 1024,
        streamingBodyCaptureBytes: Int = 256 * 1024,
        liveBodyEmitBytes: Int = 512 * 1024,
        connectTimeoutSeconds: Int = 15,
        requestTimeoutSeconds: Int = 120,
        http2DecodingEnabled: Bool = true,
        http2ClientLegEnabled: Bool = false
    ) {
        self.host = host
        self.port = port
        self.socksPort = socksPort
        self.verifyUpstreamCertificates = verifyUpstreamCertificates
        self.upstreamSOCKS = upstreamSOCKS
        self.maxRequestBodyBytes = maxRequestBodyBytes
        self.maxCapturedRequestBodyBytes = maxCapturedRequestBodyBytes
        self.maxCapturedResponseBodyBytes = maxCapturedResponseBodyBytes
        self.streamingBodyCaptureBytes = streamingBodyCaptureBytes
        self.liveBodyEmitBytes = liveBodyEmitBytes
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.http2DecodingEnabled = http2DecodingEnabled
        self.http2ClientLegEnabled = http2ClientLegEnabled
    }
}

public enum ProxyKitError: Error, CustomStringConvertible {
    case tlsSetup(String)
    case malformedRequest(String)
    case upstreamConnect(String)
    case requestTooLarge(Int)

    public var description: String {
        switch self {
        case .tlsSetup(let detail): return "TLS setup failed: \(detail)"
        case .malformedRequest(let detail): return "Malformed request: \(detail)"
        case .upstreamConnect(let detail): return "Upstream connection failed: \(detail)"
        case .requestTooLarge(let limit): return "Request body exceeds the \(limit) byte limit"
        }
    }
}

/// Signals emitted by the engine as flows progress.
public enum ProxyEvent: Sendable {
    /// A flow was created, updated, completed, or failed. Upsert by `Flow.id`.
    case flow(Flow)
    /// The engine started or stopped listening.
    case stateChanged(isRunning: Bool, port: Int)
    /// A non-fatal engine-level diagnostic.
    case diagnostic(String)
}
