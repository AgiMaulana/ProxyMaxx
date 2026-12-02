import Foundation

/// Reads whether an Android device's **system** trust store still holds the ProxyMaxx CA.
///
/// The installer puts the CA on a tmpfs over `/system/etc/security/cacerts` and bind-mounts
/// that into every app's mount namespace, so a reboot clears it while the device keeps
/// working. That is the failure this probe exists to catch: the tunnel can reconnect after a
/// reboot and intercept TLS with a CA the device no longer trusts, which looks like "no
/// internet" in every app rather than like a certificate problem.
///
/// Read-only: one `openssl` call on the Mac for the file name, then a single `adb shell test`.
public enum AndroidCertificateProbe {
    /// The name the platform's system store uses for this certificate.
    ///
    /// `subject_hash_old` is what `install_certificate_android_emulator.sh` names the file,
    /// so both sides agree without sharing a format. Computed from the PEM the app already
    /// holds rather than from a path, so nothing has to be written to disk first.
    public static func systemStoreFileName(forPEMCertificate pem: String) -> String? {
        guard !pem.isEmpty,
              let result = try? Shell.run(
                  "/usr/bin/openssl",
                  ["x509", "-inform", "PEM", "-subject_hash_old", "-noout"],
                  stdin: pem
              ),
              result.succeeded else {
            return nil
        }
        let hash = result.output
            .split(separator: "\n")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hash.isEmpty else { return nil }
        return "\(hash).0"
    }

    /// True when `fileName` is in the device's system store, false when it is not, and nil
    /// when the question could not be asked (no adb, device gone, shell refused).
    ///
    /// `nil` is deliberately distinct from false: an unreachable device must not raise a
    /// "certificate missing" warning the user cannot act on.
    public static func systemStoreHasCertificate(serial: String, fileName: String) -> Bool? {
        guard let adb = AndroidToolchain.adbPath(), !serial.isEmpty, !fileName.isEmpty else {
            return nil
        }
        let path = "/system/etc/security/cacerts/\(fileName)"
        guard let result = try? Shell.run(adb, ["-s", serial, "shell", "test", "-f", path]) else {
            return nil
        }
        // `adb shell` reports the device's exit status, so 1 means "checked, not there".
        if result.succeeded { return true }
        return result.status == 1 ? false : nil
    }

    /// The tunnel package the installer puts on a device.
    public static let tunnelPackage = "com.proxymaxx.vpn"

    /// Whether the tunnel app is installed, which is the marker that this device was set up
    /// by ProxyMaxx before. The guide uses it so the reboot warning is never raised for a
    /// device that was simply never configured.
    public static func tunnelInstalled(serial: String) -> Bool? {
        guard let adb = AndroidToolchain.adbPath(), !serial.isEmpty else { return nil }
        guard let result = try? Shell.run(adb, ["-s", serial, "shell", "pm", "path", tunnelPackage]) else {
            return nil
        }
        // `pm path` exits 1 for a package that is simply not installed, which is the
        // answer, not a failure to ask.
        if !result.succeeded { return result.status == 1 ? false : nil }
        return !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
