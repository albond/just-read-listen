import Foundation
import Security

/// Secrets for voice services: API keys, tokens, server addresses that carry one. They live only in the
/// Keychain, never in the library folder or the settings, and reach the user's other devices through iCloud
/// Keychain when it is on.
nonisolated enum KeyStore {
    /// A UI test run keeps its secrets apart, on this device only, so it never reads, writes or removes the reader's
    /// own (on the Mac the test app shares the reader's Keychain and iCloud Keychain).
    private static let service = UITestMode.isOn ? "JustReadListen.uiTests" : "JustReadListen.voices"

    /// The secret stored under a name, if any.
    static func get(_ account: String) -> String? {
        for shared in modes {
            var query = base(account, shared: shared)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }

    /// Stores a secret, or removes it when it is empty. Spaces and line breaks around it go unless `trimming`
    /// is false, for a password that may start or end with one. True when the Keychain took the change.
    @discardableResult
    static func set(_ value: String?, for account: String, trimming: Bool = true) -> Bool {
        let stored = trimming ? value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : value ?? ""
        guard !stored.isEmpty else { return remove(account) }
        let data = Data(stored.utf8)
        for shared in modes {
            let update = SecItemUpdate(base(account, shared: shared) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if update == errSecSuccess { return true }
            if update == errSecMissingEntitlement { continue }
            var item = base(account, shared: shared)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let added = SecItemAdd(item as CFDictionary, nil)
            if added == errSecSuccess { return true }
            // A build without the entitlement the shared keychain needs keeps the secret on this Mac only.
            if added != errSecMissingEntitlement { return false }
        }
        return false
    }

    @discardableResult
    static func remove(_ account: String) -> Bool {
        var removed = true
        for shared in modes {
            let status = SecItemDelete(base(account, shared: shared) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound, status != errSecMissingEntitlement { removed = false }
        }
        return removed
    }

    static func has(_ account: String) -> Bool { get(account) != nil }

    /// The shared keychain first (synchronised through iCloud), then, on the Mac, the login keychain for builds
    /// that may not use the shared one. A UI test run only this device's.
    private static var modes: [Bool] {
        if UITestMode.isOn { return [false] }
        #if os(macOS)
        return [true, false]
        #else
        return [true]
        #endif
    }

    private static func base(_ account: String, shared: Bool) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        if shared {
            query[kSecAttrSynchronizable as String] = true
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}
