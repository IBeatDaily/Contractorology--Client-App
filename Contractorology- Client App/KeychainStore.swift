import Foundation
import Security

/// Stores the login token and this phone's device id in the Keychain (never in UserDefaults).
enum KeychainStore {
    private static let service = "com.brandonkoch.Contractorology"
    private static let account = "authToken"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func loadToken() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else { return nil }
        return token
    }

    static func saveToken(_ token: String) {
        let data = Data(token.utf8)
        // Set the accessibility on update too, so an item saved by an older build is moved to
        // this-device-only (never synced to iCloud Keychain, never restored to another device).
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = false
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func deleteToken() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    // MARK: Device id

    private static let deviceAccount = "deviceID"

    /// Kept in memory once read, so every login in this launch sends the same id even if the
    /// Keychain can't be written (for example before the phone's first unlock).
    private static var cachedDeviceID: String?

    private static var deviceQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: deviceAccount,
        ]
    }

    /// This phone's id for admin device approval: two UUIDs joined without dashes, made once and kept
    /// in the Keychain on this device only (never synced, never restored to another phone). It is not
    /// deleted on logout, so an approved phone stays approved.
    static func deviceID() -> String {
        if let cachedDeviceID { return cachedDeviceID }
        if let saved = loadDeviceID() {
            cachedDeviceID = saved
            return saved
        }
        let new = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        var add = deviceQuery
        add[kSecValueData as String] = Data(new.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            if let saved = loadDeviceID() {
                cachedDeviceID = saved
                return saved
            }
            // An unreadable leftover item: replace it with the new id.
            let update: [String: Any] = [
                kSecValueData as String: Data(new.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            SecItemUpdate(deviceQuery as CFDictionary, update as CFDictionary)
        }
        cachedDeviceID = new
        return new
    }

    private static func loadDeviceID() -> String? {
        var query = deviceQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let id = String(data: data, encoding: .utf8),
              id.count >= 16 else { return nil }
        return id
    }
}
