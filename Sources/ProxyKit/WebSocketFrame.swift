import Foundation
import NIOCore

/// One WebSocket frame as it appeared on the wire.
struct WebSocketFrame: Sendable {
    let isFinal: Bool
    let opcode: UInt8
    let payload: Data

    /// The name the inspector, the CLI and the rules share for an opcode.
    static func name(forOpcode opcode: UInt8) -> String {
        switch opcode {
        case 0x0: return "continuation"
        case 0x1: return "text"
        case 0x2: return "binary"
        case 0x8: return "close"
        case 0x9: return "ping"
        case 0xA: return "pong"
        default: return "reserved"
        }
    }

    /// The opcode behind a name. Nil for anything the tool does not name, so a typo in
    /// a push fails instead of writing a `reserved` frame a peer must reject.
    static func opcode(forName name: String) -> UInt8? {
        switch name.lowercased() {
        case "continuation": return 0x0
        case "text": return 0x1
        case "binary": return 0x2
        case "close": return 0x8
        case "ping": return 0x9
        case "pong": return 0xA
        default: return nil
        }
    }

    /// Frame a payload for the wire.
    ///
    /// Masking is per direction and not optional in practice: RFC 6455 §5.3 requires
    /// every client-to-server frame to carry a fresh, unpredictable mask and forbids a
    /// mask on server-to-client frames. Getting it wrong is a `1002` close from every
    /// browser, so the caller names the direction and this encoder obeys it.
    ///
    /// The mask key is injectable so a test can assert exact bytes; production callers
    /// omit it and get a system-random key.
    static func encode(
        opcode: UInt8,
        payload: Data,
        masked: Bool,
        isFinal: Bool = true,
        maskKey: [UInt8]? = nil
    ) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: payload.count + 14)
        buffer.writeInteger(UInt8((isFinal ? 0x80 : 0x00) | (opcode & 0x0F)))

        let maskBit: UInt8 = masked ? 0x80 : 0
        switch payload.count {
        case 0...125:
            buffer.writeInteger(maskBit | UInt8(payload.count))
        case 126...Int(UInt16.max):
            buffer.writeInteger(maskBit | 126)
            buffer.writeInteger(UInt16(payload.count), endianness: .big)
        default:
            buffer.writeInteger(maskBit | 127)
            buffer.writeInteger(UInt64(payload.count), endianness: .big)
        }

        guard masked else {
            buffer.writeBytes(payload)
            return buffer
        }

        var key = maskKey ?? []
        if key.count != 4 {
            var generator = SystemRandomNumberGenerator()
            key = (0..<4).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        buffer.writeBytes(key)

        var maskedPayload = payload
        maskedPayload.withUnsafeMutableBytes { bytes in
            for index in 0..<bytes.count {
                bytes[index] ^= key[index % 4]
            }
        }
        buffer.writeBytes(maskedPayload)
        return buffer
    }
}

/// Incrementally splits a byte stream into WebSocket frames.
///
/// This observes a copy of the bytes the relay already forwarded, so a frame the
/// parser cannot make sense of never changes what the peer receives.
struct WebSocketFrameParser {
    /// Frames up to this size are parsed. Anything larger stops capture for the
    /// direction instead of buffering without bound.
    static let maximumFrameBytes = 16 * 1024 * 1024

    private var buffer: [UInt8] = []
    private var readIndex = 0
    private var disabled = false

    mutating func consume(_ source: ByteBuffer) -> [WebSocketFrame] {
        guard !disabled else { return [] }
        buffer.append(contentsOf: source.readableBytesView)

        var frames: [WebSocketFrame] = []
        while let frame = nextFrame() {
            frames.append(frame)
        }
        if readIndex > 0 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
        return frames
    }

    private mutating func nextFrame() -> WebSocketFrame? {
        guard buffer.count - readIndex >= 2 else { return nil }

        let firstByte = buffer[readIndex]
        let secondByte = buffer[readIndex + 1]
        let isFinal = firstByte & 0x80 != 0
        let opcode = firstByte & 0x0F
        let isMasked = secondByte & 0x80 != 0
        var payloadLength = Int(secondByte & 0x7F)
        var headerEnd = readIndex + 2

        switch payloadLength {
        case 126:
            guard buffer.count - headerEnd >= 2 else { return nil }
            payloadLength = Int(buffer[headerEnd]) << 8 | Int(buffer[headerEnd + 1])
            headerEnd += 2

        case 127:
            guard buffer.count - headerEnd >= 8 else { return nil }
            var length: UInt64 = 0
            for offset in 0..<8 {
                length = (length << 8) | UInt64(buffer[headerEnd + offset])
            }
            headerEnd += 8
            guard length <= UInt64(Self.maximumFrameBytes) else {
                disableCapture()
                return nil
            }
            payloadLength = Int(length)

        default:
            break
        }

        let maskLength = isMasked ? 4 : 0
        guard payloadLength <= Self.maximumFrameBytes else {
            disableCapture()
            return nil
        }
        guard buffer.count - headerEnd >= maskLength + payloadLength else { return nil }

        var mask: [UInt8] = []
        if isMasked {
            mask = Array(buffer[headerEnd..<(headerEnd + 4)])
            headerEnd += 4
        }

        var payload = Data(buffer[headerEnd..<(headerEnd + payloadLength)])
        if isMasked {
            payload.withUnsafeMutableBytes { bytes in
                for index in 0..<bytes.count {
                    bytes[index] ^= mask[index % 4]
                }
            }
        }

        readIndex = headerEnd + payloadLength
        return WebSocketFrame(isFinal: isFinal, opcode: opcode, payload: payload)
    }

    private mutating func disableCapture() {
        disabled = true
        buffer.removeAll(keepingCapacity: false)
        readIndex = 0
    }
}
