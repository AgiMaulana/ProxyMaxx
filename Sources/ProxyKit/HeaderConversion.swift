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
    /// chunked framing has no meaning when DATA frames already carry the length.
    init(hpack headers: HPACKHeaders) {
        var entries: [Header] = []
        entries.reserveCapacity(headers.count)
        for header in headers where !header.name.hasPrefix(":") {
            if HTTP2ForbiddenHeaders.contains(header.name.lowercased()) { continue }
            entries.append(Header(name: header.name, value: header.value))
        }
        self.init(entries)
    }
}

/// Header fields that belong to the HTTP/1.1 connection, not the message, and are
/// therefore illegal (or meaningless) in an h2 header block.
private let HTTP2ForbiddenHeaders: Set<String> = [
    "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te",
]

extension HTTPVersion {
    var flowString: String { "HTTP/\(major).\(minor)" }
}

extension ByteBuffer {
    /// Copy the readable bytes into `Data` without consuming them.
    var data: Data { Data(readableBytesView) }
}
