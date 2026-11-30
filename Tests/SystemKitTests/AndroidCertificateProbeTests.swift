import XCTest
@testable import SystemKit

/// The probe decides whether the guide warns that a reboot took the CA away. It has to name
/// the file exactly as `install_certificate_android_emulator.sh` does, or it reports a false
/// alarm against a healthy device.
final class AndroidCertificateProbeTests: XCTestCase {
    /// A throwaway ProxyMaxx-shaped root CA. `subject_hash_old` is 419ea8d6.
    private let pem = """
    -----BEGIN CERTIFICATE-----
    MIIDEDCCAfigAwIBAgIJAILCwBVvsZ2uMA0GCSqGSIb3DQEBCwUAMD0xGjAYBgNV
    BAMMEVByb3h5TWF4eCBSb290IENBMRIwEAYDVQQKDAlQcm94eU1heHgxCzAJBgNV
    BAYTAlVTMB4XDTI2MTEzMDA0MjcyN1oXDTM2MTEyNzA0MjcyN1owPTEaMBgGA1UE
    AwwRUHJveHlNYXh4IFJvb3QgQ0ExEjAQBgNVBAoMCVByb3h5TWF4eDELMAkGA1UE
    BhMCVVMwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCveV7GsbEQTkHm
    h2equU/0i2ZMhyv3TuYyzCoqA2YOlVDgyIGeJzna2E4cWJvjkt+KAAyBRMkBQhlO
    bn1aYae8VVilhXw7KCIoh8MnFQdHA76I2ZJOMfhKdQRU0b8c9K3XMcFxKyAqXNOx
    ZDcttRUBFPrqKiBUHpOzkBUlAoQn1KuhWDu5anpzwOtxOUHvhdncKnAwnFjrbomt
    nbwpNF6uFzIn9WovRspyhN4XdHu3Nq6tIPaNbgU36FioCvuvdnQxXUht1zCqlyzV
    PZmE3uuMilN21NueMlk7mRZTiYzDpyuVbnERCvBG7h8gteJKYWHxnUskNUfx2mxf
    4om5yBBTAgMBAAGjEzARMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQAD
    ggEBAJwGwIvV0Tnb3kBLVuDinbt4VGa6QMmslS9crchaAVtH4lbQ9KdyB0CZv9lX
    e21Hc+fIyw1MUIaD/hP7UwL+W1I02/HmRgFdoCCXJWsnlC/cdI0wbfDtcETxRKXG
    Nuak1jlinG44zcNFfHslxPAIC1i8cfoEY1XzFMKBo2dfxDDluzNP0z6tNoCus02r
    ca2K4SY+E8HmPGQpWhelXkvuWd96eeancZu3g/28FvwbcXwp0/UnVowSTfvoyfnA
    jzWkDIIq/CrpcWOtPQppG9iuzpGdyZ628YONnJl2vg6b1jTPaKf1BB06KtEwDdyy
    Rn3v9rC+BjdCNwf+/FXuLAIr058=
    -----END CERTIFICATE-----
    """

    func testNamesTheFileTheInstallerWrites() {
        XCTAssertEqual(
            AndroidCertificateProbe.systemStoreFileName(forPEMCertificate: pem),
            "419ea8d6.0"
        )
    }

    func testRejectsEmptyInput() {
        XCTAssertNil(AndroidCertificateProbe.systemStoreFileName(forPEMCertificate: ""))
        XCTAssertNil(AndroidCertificateProbe.systemStoreFileName(forPEMCertificate: "not a certificate"))
    }

    /// A probe that cannot run must stay unknown: an unreachable device is not evidence that
    /// its certificate is missing.
    func testUnaskableProbeIsUnknown() {
        XCTAssertNil(AndroidCertificateProbe.systemStoreHasCertificate(serial: "", fileName: "419ea8d6.0"))
        XCTAssertNil(AndroidCertificateProbe.systemStoreHasCertificate(serial: "emulator-5554", fileName: ""))
    }
}
