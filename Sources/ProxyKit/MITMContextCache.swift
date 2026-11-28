import Foundation
import NIOSSL
import NIOCore
import CertKit
import Logging

/// Builds and caches the `NIOSSLContext` used to terminate TLS for each MITM host.
///
/// Constructing an `NIOSSLContext` involves parsing the certificate chain and key,
/// so results are memoised per host alongside the leaf certificates themselves.
actor MITMContextCache {
    private let leafCache: LeafCertificateCache
    private let minimumTLSVersion: TLSVersion
    private var contexts: [String: NIOSSLContext] = [:]
    private let logger: Logger

    init(leafCache: LeafCertificateCache, minimumTLSVersion: TLSVersion = .tlsv12) {
        self.leafCache = leafCache
        self.minimumTLSVersion = minimumTLSVersion
        self.logger = Logger(label: "oss.proxymaxx.proxykit.mitm-context")
    }

    /// Return a server-side TLS context presenting a leaf certificate for `host`.
    ///
    /// `advertiseHTTP2` selects the ALPN-aware variant used when the origin negotiated
    /// h2 (#80): the MITM offers `h2` before `http/1.1`, so an h2-capable client picks
    /// h2 and the tunnel can be relayed per its negotiated protocol. The default context
    /// advertises nothing, byte-for-byte as before the ALPN change.
    func context(forHost host: String, advertiseHTTP2: Bool = false) async throws -> NIOSSLContext {
        let host = LeafCertificateCache.normalize(host)
        // One leaf per host backs both variants; the key distinguishes them. Hostnames
        // never contain a newline, so a marker suffix cannot collide.
        let key = advertiseHTTP2 ? host + "\nh2" : host
        if let existing = contexts[key] {
            return existing
        }
        let leaf = try await leafCache.certificate(forHost: host)
        let context = try Self.makeServerContext(
            for: leaf,
            minimumTLSVersion: minimumTLSVersion,
            advertiseHTTP2: advertiseHTTP2
        )
        contexts[key] = context
        logger.debug("built MITM TLS context", metadata: ["host": .string(host), "h2": .stringConvertible(advertiseHTTP2)])
        return context
    }

    func removeAll() {
        contexts.removeAll()
    }

    private static func makeServerContext(
        for leaf: LeafCertificate,
        minimumTLSVersion: TLSVersion,
        advertiseHTTP2: Bool
    ) throws -> NIOSSLContext {
        do {
            let certificates = try NIOSSLCertificate.fromPEMBytes(Array(leaf.certificatePEM.utf8))
            let privateKey = try NIOSSLPrivateKey(bytes: Array(leaf.privateKeyPEM.utf8), format: .pem)
            var configuration = TLSConfiguration.makeServerConfiguration(
                certificateChain: certificates.map { .certificate($0) },
                privateKey: .privateKey(privateKey)
            )
            configuration.minimumTLSVersion = minimumTLSVersion
            if advertiseHTTP2 {
                // Preference order matters: ALPN selection takes the first client-offered
                // protocol present in this list, and an h2-capable client must get h2.
                configuration.applicationProtocols = ["h2", "http/1.1"]
            }
            return try NIOSSLContext(configuration: configuration)
        } catch {
            throw ProxyKitError.tlsSetup("\(error)")
        }
    }
}
