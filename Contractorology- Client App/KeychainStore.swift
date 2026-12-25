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

    /// What reading a Keychain item found.
    enum ReadResult {
        case found(String)
        /// No item (or an empty or unreadable one).
        case missing
        /// The Keychain can't be read yet: the phone hasn't been unlocked since it restarted. Try again
        /// when protected data becomes available. Never treat this as logged out.
        case locked
    }

    static func loadToken() -> String? {
        if case .found(let token) = readToken() { return token }
        return nil
    }

    static func readToken() -> ReadResult {
        read(baseQuery) { !$0.isEmpty }
    }

    private static func read(_ base: [String: Any], isValid: (String) -> Bool) -> ReadResult {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecInteractionNotAllowed { return .locked }
        guard status == errSecSuccess,
              let data = result as? Data,
              let text = String(data: data, encoding: .utf8),
              isValid(text) else { return .missing }
        return .found(text)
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
    ///
    /// Nil only while the Keychain is locked (the phone hasn't been unlocked since it restarted). A new id
    /// is never made then, because the saved one may still be there.
    static func deviceID() -> String? {
        if let cachedDeviceID { return cachedDeviceID }
        switch loadDeviceID() {
        case .found(let saved):
            cachedDeviceID = saved
            return saved
        case .locked:
            return nil
        case .missing:
            break
        }
        let new = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        var add = deviceQuery
        add[kSecValueData as String] = Data(new.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecInteractionNotAllowed { return nil }
        if status == errSecDuplicateItem {
            switch loadDeviceID() {
            case .found(let saved):
                cachedDeviceID = saved
                return saved
            case .locked:
                return nil
            case .missing:
                // An unreadable leftover item: replace it with the new id.
                let update: [String: Any] = [
                    kSecValueData as String: Data(new.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                if SecItemUpdate(deviceQuery as CFDictionary, update as CFDictionary) == errSecInteractionNotAllowed {
                    return nil
                }
            }
        }
        cachedDeviceID = new
        return new
    }

    private static func loadDeviceID() -> ReadResult {
        read(deviceQuery) { $0.count >= 16 }
    }
}
