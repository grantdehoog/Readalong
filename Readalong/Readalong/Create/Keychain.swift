import Foundation
import Security

/// A minimal Keychain wrapper for a single secret: the user's DashScope API key.
///
/// Why the Keychain and not `UserDefaults`: the key is a credential that bills the user's
/// own cloud account. `UserDefaults` is a plist on disk readable by anything with the
/// container — the Keychain is the right home for a secret, and tvOS *does* support it
/// (a small, generic-password item). We deliberately keep this tiny: one service, a
/// caller-supplied account, string in / string out, plus delete. The key is NEVER logged.
///
/// tvOS note: the Apple TV Keychain is device-local (no iCloud Keychain on tvOS), so the
/// stored key lives only on this Apple TV — exactly what we want for a BYO-key secret.
enum Keychain {
    /// All Readalong secrets share this service; the `account` distinguishes items.
    /// Matches the app's bundle id so it never collides with another app's items.
    static let service = "com.readalong.tv"

    /// Store (or overwrite) a string for `account`. Returns `true` on success.
    ///
    /// Implemented as delete-then-add so it works whether or not an item already exists
    /// (simpler and more robust than branching on `SecItemUpdate`). The item is marked
    /// `kSecAttrAccessibleAfterFirstUnlock` so it's readable in the background but still
    /// protected at rest.
    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        delete(account: account)   // idempotent overwrite
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String:   data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// Read the string for `account`, or `nil` if absent / unreadable. Never logs the value.
    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else { return nil }
        return string
    }

    /// Remove the item for `account`. Succeeds whether or not it existed.
    @discardableResult
    static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
