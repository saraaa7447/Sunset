import Foundation
import Security

/// Stores the current Bluesky session in the macOS Keychain instead of a JSON
/// file. The item is readable only while the device is unlocked.
enum SessionKeychain {
    private static let service = "Sunset Session"
    private static let account = "current"

    static func load() -> [String: String]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let cookies = try? JSONDecoder().decode([String: String].self, from: data),
              !cookies.isEmpty else {
            if status != errSecSuccess && status != errSecItemNotFound {
                NSLog("Sunset: couldn’t read the session from the macOS Keychain (status %d)", status)
            }
            return nil
        }
        return cookies
    }

    @discardableResult
    static func save(_ cookies: [String: String]) -> Bool {
        guard !cookies.isEmpty else {
            clear()
            return true
        }
        guard let data = try? JSONEncoder().encode(cookies) else {
            NSLog("Sunset: couldn’t encode the session")
            return false
        }

        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(
            base as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            NSLog("Sunset: couldn’t update the session in the macOS Keychain (status %d)", updateStatus)
            return false
        }

        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        if addStatus != errSecSuccess {
            NSLog("Sunset: couldn’t save the session to the macOS Keychain (status %d)", addStatus)
        }
        return addStatus == errSecSuccess
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
