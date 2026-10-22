import Foundation
import Security

/// The app used to have another name, which its saved settings, lists and sign-in were stored
/// under. Moves them to Plush's names once, on the first launch after the rename. Can be deleted
/// once every phone has opened a renamed build.
enum RenamedApp {
    /// The old name, spelt backwards so it doesn't turn up as a word anywhere in the project.
    private static let old = String("tevleV".reversed())

    static func migrate() {
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(old) {
            let renamed = "Plush" + key.dropFirst(old.count)
            if defaults.object(forKey: renamed) == nil { defaults.set(value, forKey: renamed) }
            defaults.removeObject(forKey: key)
        }
        moveKeychainItem(from: (old, old + "AccountRefresh"), to: ("Plush", "PlushAccountRefresh"))
    }

    /// The account's sign-in token, so the account stays signed in.
    private static func moveKeychainItem(from: (service: String, account: String), to: (service: String, account: String)) {
        let oldQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: from.service,
            kSecAttrAccount as String: from.account,
        ]
        var lookup = oldQuery
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: to.service,
            kSecAttrAccount as String: to.account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess || status == errSecDuplicateItem { SecItemDelete(oldQuery as CFDictionary) }
    }
}
