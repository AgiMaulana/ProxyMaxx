import Foundation
import NIOHTTP1
import NIOCore
import NIOHPACK
import FlowKit

extension FlowKit.HTTPHeaders {
    /// Convert from NIOHTTP1's header collection, preserving order and duplicates.
    init(nio headers: NIOHTTP1.HTTPHeaders) {
        self.init(headers.map { Header(name: $0.name, value: $0.value) })
    }

    /// Render into NIOHTTP1's header collection.
    var nio: NIOHTTP1.HTTPHeaders {
        var headers = NIOHTTP1.HTTPHeaders()
        headers.reserveCapacity(entries.count)
        for entry in entries {
            headers.add(name: entry.name, value: entry.value)
        }
        return headers
    }

    /// Map an h2 HPACK header block into FlowKit headers (#82).
    ///
    /// The pseudo-headers (`:method`, `:path`, …) are consumed by the mapping into the
    /// request/response fields, and the connection-framing headers h2 forbids
    /// (RFC 7540 § 8.1.2.2) are dropped — `Transfer-Encoding` in particular, whose
    /// chunked framing has no meaning when DATA frames already carry the length. The
    /// one exception is `te: trailers`, which § 8.1.2.2 explicitly allows in a request
    /// and which gRPC requires: dropping it would hide what the client actually sent
    /// and produce a replay (`CodeGenKit`) the origin rejects.
    init(hpack headers: HPACKHeaders) {
        var entries: [Header] = []
        entries.reserveCapacity(headers.count)
        for header in headers where !header.name.hasPrefix(":") {
            let name = header.name.lowercased()
            if HTTP2ForbiddenHeaders.contains(name), !Self.isAllowedTeHeader(name: name, value: header.value) { continue }
            entries.append(Header(name: header.name, value: header.value))
        }
        self.init(entries)
    }

    /// `te` survives capture only as the value h2 permits (`trailers`, case-insensitive).
    private static func isAllowedTeHeader(name: String, value: String) -> Bool {
        name == "te" && value.lowercased() == "trailers"
    }
}

/// Header fields that belong to the HTTP/1.1 connection, not the message, and are
/// therefore illegal (or meaningless) in an h2 header block.
let HTTP2ForbiddenHeaders: Set<String> = [
    "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te",
]

extension HPACKHeaders {
    /// Render FlowKit headers into an h2 response header block (#83).
    ///
    /// Used for responses the proxy synthesizes locally (Map Local): the status
    /// pseudo-header leads, connection-framing fields h2 forbids are dropped, and
    /// `Content-Length` — when a body is carried — is set from the body the proxy
    /// actually frames rather than from whatever the source file claimed.
    init(statusCode: Int, headers: FlowKit.HTTPHeaders, contentLength: Int?) {
        self.init()
        self.add(name: ":status", value: "\(statusCode)")
        for entry in headers.entries {
            let name = entry.name.lowercased()
            if HTTP2ForbiddenHeaders.contains(name) { continue }
            if name == "content-length" { continue }
            // h2 requires header field names to be lowercase (RFC 7540 § 8.1.2); the
            // mapped file's headers keep their HTTP/1.1 spelling.
            self.add(name: name, value: entry.value)
        }
        if let contentLength {
            self.add(name: "content-length", value: "\(contentLength)")
        }
    }
}

extension HTTPVersion {
    var flowString: String { "HTTP/\(major).\(minor)" }
}

extension ByteBuffer {
    /// Copy the readable bytes into `Data` without consuming them.
    var data: Data { Data(readableBytesView) }
}
