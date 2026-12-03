import Foundation
import Security
import Branding

public enum InletClientIdentityKeychainError: Error, CustomStringConvertible {
    case status(OSStatus)

    public var description: String {
        switch self {
        case .status(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain error: \(message)"
        }
    }
}

/// Passphrases for Reverse Proxy client identities, kept in the login keychain.
///
/// `rules.json` stores only the certificate and key paths. The passphrase is keyed by the
/// entry's UUID, so a copied rules file never carries a secret and an entry that names a
/// protected identity still finds its passphrase on every launch.
public enum InletClientIdentityKeychain {
    public static let service = "\(Brand.bundleIdentifier).inlet-client-identity"

    private static func query(for ruleID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ruleID.uuidString
        ]
    }

    /// The stored passphrase, or nil when the entry has none.
    public static func password(for ruleID: UUID) -> String? {
        var lookup = query(for: ruleID)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Store the passphrase, or delete the item when `password` is nil or empty.
    public static func setPassword(_ password: String?, for ruleID: UUID) throws {
        guard let password, !password.isEmpty else {
            let status = SecItemDelete(query(for: ruleID) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw InletClientIdentityKeychainError.status(status)
            }
            return
        }

        let data = Data(password.utf8)
        let attributes = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query(for: ruleID) as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw InletClientIdentityKeychainError.status(updateStatus)
        }

        var item = query(for: ruleID)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw InletClientIdentityKeychainError.status(addStatus)
        }
    }

    /// Remove the passphrase when the entry itself is deleted.
    public static func removePassword(for ruleID: UUID) {
        _ = SecItemDelete(query(for: ruleID) as CFDictionary)
    }
}
