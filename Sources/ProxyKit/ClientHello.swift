import NIOCore

/// Reads the ALPN protocol list out of a raw TLS ClientHello.
///
/// Phase 1 of HTTP/2 support (#80) has to know the client's offered protocols *before*
/// its TLS handshake is answered: the MITM side advertises only what the origin can
/// actually speak, and mirroring that requires the offer in hand first. The offer exists
/// in exactly one place — the ClientHello, whose bytes the engine already holds at
/// tunnel setup (buffered while the CONNECT handshake is acknowledged, or replayed from
/// the SOCKS5 classification) — so the extension is parsed straight out of the record
/// rather than negotiated after the fact.
///
/// Every read is bounds-checked and the parse never throws: anything unexpected — a
/// record that is not a ClientHello, a truncated field, an ALPN list whose lengths do
/// not add up — reports no offer, which leaves the pre-ALPN behavior untouched.
enum ClientHello {
    /// Outcome of inspecting the tunnel bytes buffered so far.
    enum InspectResult: Equatable {
        /// A ClientHello was present and completely buffered. The payloads are its ALPN
        /// offers in the order the client prefers them; an empty list means the hello
        /// carried no ALPN extension. `serverName` is the SNI host, when the client sent
        /// one — a Reverse Proxy listener names its leaf certificate from it.
        case complete(protocols: [String], serverName: String?)
        /// Not enough bytes to decide; the next tunnel read may change the answer.
        case needMore
        /// These bytes are definitely not a ClientHello (wrong record or handshake type).
        case notAClientHello
    }

    /// First byte of a TLS record carrying a handshake.
    private static let handshakeRecord: UInt8 = 0x16
    /// Handshake message type of a ClientHello.
    private static let clientHelloType: UInt8 = 0x01
    /// ALPN protocol list extension (RFC 7301 §4).
    private static let alpnExtensionType: UInt16 = 0x0010
    /// Server name indication (RFC 6066 §3).
    private static let serverNameExtensionType: UInt16 = 0x0000

    /// TLS record header (type + version + 16-bit length).
    private static let recordHeaderLength = 5
    /// TLS handshake header (type + 24-bit length).
    private static let handshakeHeaderLength = 4

    static func inspect(_ input: ByteBuffer) -> InspectResult {
        // A working copy: the reads below advance a cursor, and the caller's buffer
        // stays untouched so the exact bytes can still be replayed into the TLS handler.
        var bytes = input
        let start = bytes.readerIndex

        guard bytes.readableBytes >= recordHeaderLength else { return .needMore }
        guard bytes.getInteger(at: start, as: UInt8.self) == handshakeRecord else {
            return .notAClientHello
        }
        guard let recordLength = bytes.getInteger(at: start + 3, as: UInt16.self).map(Int.init) else {
            return .needMore
        }
        guard bytes.readableBytes >= recordHeaderLength + recordLength else { return .needMore }
        guard bytes.getInteger(at: start + recordHeaderLength, as: UInt8.self) == clientHelloType else {
            return .notAClientHello
        }
        // A record too small to carry the handshake header can never be a ClientHello.
        guard recordLength >= handshakeHeaderLength else { return .notAClientHello }

        // The handshake length is three bytes (UInt24), starting one byte into the header.
        let hi = UInt32(bytes.getInteger(at: start + 6, as: UInt8.self) ?? 0)
        let mid = UInt32(bytes.getInteger(at: start + 7, as: UInt8.self) ?? 0)
        let lo = UInt32(bytes.getInteger(at: start + 8, as: UInt8.self) ?? 0)
        let helloLength = Int(hi << 16 | mid << 8 | lo)
        guard bytes.readableBytes >= recordHeaderLength + handshakeHeaderLength + helloLength else {
            // A ClientHello fragmented across TLS records; the rest may still arrive.
            return .needMore
        }

        bytes.moveReaderIndex(to: start + recordHeaderLength + handshakeHeaderLength)

        // ClientHello body: legacy_version (2) + random (32).
        guard bytes.readBytes(length: 34) != nil else { return .notAClientHello }
        // session_id
        guard let sessionIDLength: UInt8 = bytes.readInteger(),
              bytes.readBytes(length: Int(sessionIDLength)) != nil
        else { return .notAClientHello }
        // cipher_suites
        guard let cipherSuitesLength: UInt16 = bytes.readInteger(),
              bytes.readBytes(length: Int(cipherSuitesLength)) != nil
        else { return .notAClientHello }
        // compression_methods
        guard let compressionLength: UInt8 = bytes.readInteger(),
              bytes.readBytes(length: Int(compressionLength)) != nil
        else { return .notAClientHello }
        // extensions
        guard let extensionsLength: UInt16 = bytes.readInteger() else { return .notAClientHello }

        var remaining = Int(extensionsLength)
        var protocols: [String] = []
        var serverName: String?
        while remaining >= 4 {
            guard let type: UInt16 = bytes.readInteger(),
                  let length: UInt16 = bytes.readInteger(),
                  Int(length) <= remaining - 4
            else { return .notAClientHello }
            remaining -= 4 + Int(length)

            switch type {
            case alpnExtensionType:
                guard let parsed = parseALPNList(bytes: &bytes, payloadLength: Int(length)) else {
                    return .notAClientHello
                }
                protocols = parsed
            case serverNameExtensionType:
                serverName = parseServerName(bytes: &bytes, payloadLength: Int(length))
            default:
                guard bytes.readBytes(length: Int(length)) != nil else { return .notAClientHello }
            }
        }
        // A well-formed ClientHello without an ALPN extension (or with a trailing
        // fragment too short to be one) simply offers nothing.
        return .complete(protocols: protocols, serverName: serverName)
    }

    /// ServerNameList: a 16-bit total length, then one or more typed, length-prefixed
    /// names. Only `host_name` (type 0) is meaningful here; anything else is skipped.
    private static func parseServerName(bytes: inout ByteBuffer, payloadLength: Int) -> String? {
        guard payloadLength >= 2, let listLength: UInt16 = bytes.readInteger(),
              Int(listLength) == payloadLength - 2
        else { return nil }

        var remaining = Int(listLength)
        while remaining >= 3 {
            guard let nameType: UInt8 = bytes.readInteger(),
                  let nameLength: UInt16 = bytes.readInteger(),
                  Int(nameLength) <= remaining - 3,
                  let name = bytes.readBytes(length: Int(nameLength))
            else { return nil }
            remaining -= 3 + Int(nameLength)
            if nameType == 0 { return String(decoding: name, as: UTF8.self) }
        }
        return nil
    }

    /// protocol_name_list: a 16-byte total length, then length-prefixed name entries.
    private static func parseALPNList(bytes: inout ByteBuffer, payloadLength: Int) -> [String]? {
        guard payloadLength >= 2, let listLength: UInt16 = bytes.readInteger(),
              Int(listLength) == payloadLength - 2
        else { return nil }

        var protocols: [String] = []
        var remaining = Int(listLength)
        while remaining > 0 {
            guard let nameLength: UInt8 = bytes.readInteger(),
                  Int(nameLength) <= remaining - 1,
                  let name = bytes.readBytes(length: Int(nameLength))
            else { return nil }
            remaining -= 1 + Int(nameLength)
            protocols.append(String(decoding: name, as: UTF8.self))
        }
        return protocols
    }
}
