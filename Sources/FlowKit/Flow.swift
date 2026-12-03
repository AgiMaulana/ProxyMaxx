import Foundation

/// Where a flow originated.
public enum FlowSource: String, Codable, Sendable, CaseIterable {
    /// Captured through the local HTTP/HTTPS proxy.
    case local
    /// Captured from a remote device (iOS/Android) pointed at this proxy.
    case remoteDevice
    /// Captured through the transparent (Network Extension) proxy.
    case transparent
}

/// A single captured request/response transaction.
public struct Flow: Identifiable, Codable, Sendable {
    public var id: UUID
    public var request: HTTPRequest
    public var response: HTTPResponse?
    public var timing: FlowTiming
    /// True when the connection was TLS-terminated and decrypted by the proxy.
    public var isIntercepted: Bool
    /// Local socket owner, when macOS permits process attribution.
    public var clientApp: ClientApp?
    /// `ip:port` of the originating socket, when known.
    public var clientAddress: String?
    /// The h2 tunnel this flow traveled on, numbered per capture session. A browser
    /// multiplexing many requests over one connection emits flows that share this
    /// identifier, which is what makes connection reuse visible in the flow list.
    /// Nil for everything that did not ride a decoded h2 connection — HTTP/1.1
    /// transactions have no tunnel to name. Optional so session logs written before
    /// the field existed still decode.
    public var connectionID: Int?
    public var source: FlowSource
    public var error: String?
    /// Set when the response was answered from a Map Local file or directory, in which
    /// case this names what was served. Nil for a response that came from the network.
    public var localMapSource: String?
    /// Set when a Block rule refused the request, naming the rule that matched. Nil for
    /// everything the proxy forwarded or served. Optional so session logs written before
    /// the Allow/Block lists existed still decode.
    public var blockedBy: String?
    /// Set when a Map Remote rule sent the request to another origin, naming the rule.
    /// Optional so session logs written before Map Remote existed still decode.
    public var remappedBy: String?
    /// The origin a Map Remote rule sent the request to, for the inspector. Nil unless
    /// `remappedBy` is set.
    public var remappedTo: String?
    /// Set when the request arrived through a Reverse Proxy listener (a local port
    /// forwarding to a fixed upstream), naming the entry and the upstream. Optional so
    /// session logs written before the tool existed still decode.
    public var inletSource: String?
    /// The client certificate file a Reverse Proxy entry presented to its upstream, named
    /// by file so a failed handshake is attributable. Nil for every dial that used no
    /// per-entry identity and for entries whose identity could not be read.
    public var inletClientIdentity: String?
    /// Set when a DNS Spoofing rule sent the dial to another address, naming the rule.
    /// The captured request still names the host the client asked for; only the dial
    /// address changed. Optional so session logs written before the tool existed decode.
    public var dnsSpoofedBy: String?
    /// The address a DNS Spoofing rule dialled instead of the host's own. Nil unless
    /// `dnsSpoofedBy` is set.
    public var dnsSpoofedTo: String?
    /// Set when a Scripting rule edited or answered this exchange, naming the rule.
    /// Optional so session logs written before the tool existed still decode.
    public var scriptedBy: String?
    /// Set when a Breakpoint rule paused this exchange, naming the rule.
    /// Optional so session logs written before the tool existed still decode.
    public var breakpointedBy: String?
    /// Frames exchanged after a `101 Switching Protocols` response. Nil on everything
    /// that is not a WebSocket flow; optional so session logs written before frame
    /// capture existed still decode.
    public var webSocketMessages: [WebSocketMessage]?

    public var isPinned: Bool
    public var colorTag: Int?
    public var comment: String?
    /// True when the captured request body was truncated due to capture limits.
    public var requestBodyTruncated: Bool?
    /// True when the captured response body was truncated due to capture limits.
    public var responseBodyTruncated: Bool?
    /// True when the response was detected as streaming (e.g. MJPEG, SSE, or long-lived media).
    public var isStreamingResponse: Bool?
    /// Bumped whenever a flow's contents or state change. Used for fast caching
    /// of decoded bodies and preview diffing.
    public var revision: Int? = 0

    public init(
        id: UUID = UUID(),
        request: HTTPRequest,
        response: HTTPResponse? = nil,
        timing: FlowTiming = FlowTiming(),
        isIntercepted: Bool = false,
        clientApp: ClientApp? = nil,
        clientAddress: String? = nil,
        connectionID: Int? = nil,
        source: FlowSource = .local,
        error: String? = nil,
        localMapSource: String? = nil,
        blockedBy: String? = nil,
        remappedBy: String? = nil,
        remappedTo: String? = nil,
        inletSource: String? = nil,
        inletClientIdentity: String? = nil,
        dnsSpoofedBy: String? = nil,
        dnsSpoofedTo: String? = nil,
        scriptedBy: String? = nil,
        breakpointedBy: String? = nil,
        webSocketMessages: [WebSocketMessage]? = nil,
        isPinned: Bool = false,
        colorTag: Int? = nil,
        comment: String? = nil,
        requestBodyTruncated: Bool? = nil,
        responseBodyTruncated: Bool? = nil,
        isStreamingResponse: Bool? = nil,
        revision: Int? = 0
    ) {
        self.id = id
        self.request = request
        self.response = response
        self.timing = timing
        self.isIntercepted = isIntercepted
        self.clientApp = clientApp
        self.clientAddress = clientAddress
        self.connectionID = connectionID
        self.source = source
        self.error = error
        self.localMapSource = localMapSource
        self.blockedBy = blockedBy
        self.remappedBy = remappedBy
        self.remappedTo = remappedTo
        self.inletSource = inletSource
        self.inletClientIdentity = inletClientIdentity
        self.dnsSpoofedBy = dnsSpoofedBy
        self.dnsSpoofedTo = dnsSpoofedTo
        self.scriptedBy = scriptedBy
        self.breakpointedBy = breakpointedBy
        self.webSocketMessages = webSocketMessages
        self.isPinned = isPinned
        self.colorTag = colorTag
        self.comment = comment
        self.requestBodyTruncated = requestBodyTruncated
        self.responseBodyTruncated = responseBodyTruncated
        self.isStreamingResponse = isStreamingResponse
        self.revision = revision
    }

    public var isRequestBodyTruncated: Bool { requestBodyTruncated == true }
    public var isResponseBodyTruncated: Bool { responseBodyTruncated == true }

    public var host: String { request.host }
    public var method: String { request.method }
    public var url: String { request.urlString }
    public var path: String { request.path }
    public var statusCode: Int? { response?.statusCode }
    public var isPending: Bool { response == nil && error == nil }
    /// True when the flow reached a terminal state (completion or error).
    public var isCompleted: Bool { timing.end != nil || error != nil }
    /// True when the response is marked or detected as streaming (e.g. MJPEG, SSE, video/audio).
    public var isStreaming: Bool {
        if isStreamingResponse == true { return true }
        guard let essence = response?.contentType?.essence.lowercased() else { return false }
        return essence == "multipart/x-mixed-replace"
            || essence == "text/event-stream"
            || essence.hasPrefix("video/")
            || essence.hasPrefix("audio/")
    }
    /// True when this response came from a Map Local rule rather than the network.
    public var isMappedLocally: Bool { localMapSource != nil }

    /// True when a Block rule refused this request rather than the server answering it.
    public var isBlocked: Bool { blockedBy != nil }

    /// True when a Map Remote rule sent this request to another origin.
    public var isRemapped: Bool { remappedBy != nil }

    /// True when this request arrived through a Reverse Proxy listener.
    public var isInlet: Bool { inletSource != nil }

    /// True when a DNS Spoofing rule changed the address this request was dialled against.
    public var isDNSSpoofed: Bool { dnsSpoofedBy != nil }
    /// True when a Scripting rule edited or answered this exchange.
    public var isScripted: Bool { scriptedBy != nil }
    /// True when a Breakpoint rule paused this exchange.
    public var isBreakpointed: Bool { breakpointedBy != nil }

    /// Approximate in-memory payload bytes for this flow (request body, response body, and WebSocket frames).
    public var payloadBytes: Int {
        var count = request.body.count
        if let response { count += response.body.count }
        if let webSocketMessages {
            for message in webSocketMessages {
                count += message.payload.count
            }
        }
        return count
    }
    public var state: FlowState {
        if error != nil { return .failed }
        if response != nil { return .completed }
        return .pending
    }
}

public enum FlowState: String, Sendable {
    case pending
    case completed
    case failed
}

public extension Flow {
    /// Total bytes on the wire for this flow (headers are not counted in detail).
    var responseBytes: Int { response?.body.count ?? 0 }
    var requestBytes: Int { request.body.count }
}

public extension Flow {
    /// The device the flow's peer address belongs to, once the engine has matched it against
    /// the devices `adb` reports. Not part of the session format: flows stored before the
    /// engine knew about devices keep nil, which `FlowFilter` treats as "no device".
    var connectedDevice: ConnectedDevice? { DeviceAttribution.connectedDevice(id: id) }
}

/// Device label for a peer address, resolved by the engine off the event loop.
public struct ConnectedDevice: Codable, Hashable, Sendable {
    /// `adb` serial, e.g. `emulator-5554`; the identity that survives a restart.
    public let serial: String
    /// Host-facing name shown in the sidebar, e.g. `Pixel 9 Pro (emulator-5554)`.
    public let name: String
    /// The address the device reached this Mac from.
    public let address: String

    public init(serial: String, name: String, address: String, isEmulator: Bool = false) {
        self.serial = serial
        self.name = name
        self.address = address
        self.isEmulator = isEmulator
    }

    /// True for an Android Studio AVD, so the client column draws the same `android` glyph
    /// the sidebar device row does instead of a phone. Optional in the session format: a
    /// label recorded before this field existed decodes as a physical device.
    public var isEmulator: Bool = false

    private enum CodingKeys: String, CodingKey {
        case serial, name, address, isEmulator
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serial = try container.decode(String.self, forKey: .serial)
        name = try container.decode(String.self, forKey: .name)
        address = try container.decode(String.self, forKey: .address)
        isEmulator = try container.decodeIfPresent(Bool.self, forKey: .isEmulator) ?? false
    }
}

/// Where the engine records which device a flow came from.
///
/// Flows are `Sendable` value types and are re-encoded constantly, so the label lives beside
/// them keyed by id instead of inside the struct. A bounded map keeps a long capture from
/// growing without limit; the traffic list only reads labels for the recent tail.
public enum DeviceAttribution {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var labels: [UUID: ConnectedDevice] = [:]
    nonisolated(unsafe) private static var order: [UUID] = []
    private static let limit = 50_000

    public static func connectedDevice(id: UUID) -> ConnectedDevice? {
        lock.lock(); defer { lock.unlock() }
        return labels[id]
    }

    public static func record(_ device: ConnectedDevice, for id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if labels.updateValue(device, forKey: id) == nil { order.append(id) }
        if order.count > limit {
            let excess = order.count - limit
            for stale in order.prefix(excess) { labels.removeValue(forKey: stale) }
            order.removeFirst(excess)
        }
    }

    public static func forget(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        labels.removeValue(forKey: id)
    }

    public static func reset() {
        lock.lock(); defer { lock.unlock() }
        labels.removeAll()
        order.removeAll()
    }
}
