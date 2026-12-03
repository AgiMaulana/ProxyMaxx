import Foundation
import NIOSSL
import RuleKit

/// A certificate and key presented to one Reverse Proxy entry's upstream.
///
/// The identity is resolved once per listener, not per request: reading and decrypting a
/// PKCS#12 bundle on every dial would add file I/O and BoringSSL parsing to the request
/// path. The TLS contexts are built at the same moment, so a request only pays for its
/// handshake. The passphrase comes from the login keychain, never from `rules.json`.
struct UpstreamClientIdentity: @unchecked Sendable {
    /// The file name shown in the inspector, so a handshake failure names what was sent.
    let displayName: String
    private let http1Context: NIOSSLContext
    private let http2Context: NIOSSLContext

    func context(offeringHTTP2: Bool) -> NIOSSLContext {
        offeringHTTP2 ? http2Context : http1Context
    }

    init(
        displayName: String,
        certificateChain: [NIOSSLCertificate],
        privateKey: NIOSSLPrivateKey,
        verifyUpstreamCertificates: Bool
    ) throws {
        self.displayName = displayName
        self.http1Context = try Self.makeContext(
            certificateChain: certificateChain,
            privateKey: privateKey,
            verify: verifyUpstreamCertificates,
            offerHTTP2: false
        )
        self.http2Context = try Self.makeContext(
            certificateChain: certificateChain,
            privateKey: privateKey,
            verify: verifyUpstreamCertificates,
            offerHTTP2: true
        )
    }

    private static func makeContext(
        certificateChain: [NIOSSLCertificate],
        privateKey: NIOSSLPrivateKey,
        verify: Bool,
        offerHTTP2: Bool
    ) throws -> NIOSSLContext {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = verify ? .fullVerification : .none
        if offerHTTP2 {
            tls.applicationProtocols = ["h2", "http/1.1"]
        }
        tls.certificateChain = certificateChain.map { .certificate($0) }
        tls.privateKey = .privateKey(privateKey)
        return try NIOSSLContext(configuration: tls)
    }
}

enum UpstreamClientIdentityError: Error, CustomStringConvertible {
    case noCertificate
    case missingPrivateKey(String)
    case readable(String, String)

    var description: String {
        switch self {
        case .noCertificate:
            return "the certificate file contains no certificate"
        case .missingPrivateKey(let certificate):
            return "the PEM certificate \(certificate) needs a private key file"
        case .readable(let path, let detail):
            return "could not read \(path): \(detail)"
        }
    }
}

enum UpstreamClientIdentityLoader {
    /// Resolve the entry's identity, or nil when it names no certificate.
    ///
    /// A `.p12`/`.pfx` carries its own chain and key; anything else is read as a PEM
    /// certificate and paired with `clientKeyPath`. The passphrase is looked up by the
    /// rule's id in the login keychain, which is why the rule file stays secret-free.
    static func load(
        for rule: InletRule,
        verifyUpstreamCertificates: Bool
    ) throws -> UpstreamClientIdentity? {
        guard let certificatePath = rule.clientCertificatePath else { return nil }
        let displayName = rule.clientIdentityName ?? certificatePath
        let password = InletClientIdentityKeychain.password(for: rule.id)

        let url = URL(fileURLWithPath: certificatePath)
        guard FileManager.default.isReadableFile(atPath: certificatePath) else {
            throw UpstreamClientIdentityError.readable(certificatePath, "file is missing or not readable")
        }

        if ["p12", "pfx"].contains(url.pathExtension.lowercased()) {
            return try loadPKCS12(
                at: url,
                displayName: displayName,
                password: password,
                verifyUpstreamCertificates: verifyUpstreamCertificates
            )
        }

        return try loadPEM(
            certificatePath: certificatePath,
            keyPath: rule.clientKeyPath,
            displayName: displayName,
            password: password,
            verifyUpstreamCertificates: verifyUpstreamCertificates
        )
    }

    private static func loadPKCS12(
        at url: URL,
        displayName: String,
        password: String?,
        verifyUpstreamCertificates: Bool
    ) throws -> UpstreamClientIdentity {
        do {
            let data = try Data(contentsOf: url)
            let bundle: NIOSSLPKCS12Bundle
            if let password, !password.isEmpty {
                bundle = try NIOSSLPKCS12Bundle(
                    buffer: Array(data),
                    passphrase: Array(password.utf8)
                )
            } else {
                bundle = try NIOSSLPKCS12Bundle(buffer: Array(data))
            }
            return try UpstreamClientIdentity(
                displayName: displayName,
                certificateChain: bundle.certificateChain,
                privateKey: bundle.privateKey,
                verifyUpstreamCertificates: verifyUpstreamCertificates
            )
        } catch {
            throw UpstreamClientIdentityError.readable(url.path, "\(error)")
        }
    }

    private static func loadPEM(
        certificatePath: String,
        keyPath: String?,
        displayName: String,
        password: String?,
        verifyUpstreamCertificates: Bool
    ) throws -> UpstreamClientIdentity {
        guard let keyPath else {
            throw UpstreamClientIdentityError.missingPrivateKey(displayName)
        }
        guard FileManager.default.isReadableFile(atPath: keyPath) else {
            throw UpstreamClientIdentityError.readable(keyPath, "file is missing or not readable")
        }

        do {
            let certificates = try NIOSSLCertificate.fromPEMFile(certificatePath)
            guard !certificates.isEmpty else { throw UpstreamClientIdentityError.noCertificate }

            let key: NIOSSLPrivateKey
            if let password, !password.isEmpty {
                key = try NIOSSLPrivateKey(file: keyPath, format: .pem) { setter in
                    setter(Array(password.utf8))
                }
            } else {
                key = try NIOSSLPrivateKey(file: keyPath, format: .pem)
            }

            return try UpstreamClientIdentity(
                displayName: displayName,
                certificateChain: certificates,
                privateKey: key,
                verifyUpstreamCertificates: verifyUpstreamCertificates
            )
        } catch let error as UpstreamClientIdentityError {
            throw error
        } catch {
            throw UpstreamClientIdentityError.readable(certificatePath, "\(error)")
        }
    }
}
