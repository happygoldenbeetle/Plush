import Foundation
#if canImport(Security)
import Security
#endif

/// The anonymous provider session is local to this device and excluded from iCloud sync/backups.
/// Store failures only disable persistence; they never prevent playback.
struct NetMirrorSessionStore: Sendable {
    var read: @Sendable () -> Data?
    var write: @Sendable (Data?) -> Void

    static let transient = NetMirrorSessionStore(read: { nil }, write: { _ in })
    static let secure = keychain(account: "native-session-v1")
    static let browser = keychain(account: "browser-session-v1")

    private static func keychain(account: String) -> NetMirrorSessionStore { NetMirrorSessionStore(read: {
        #if canImport(Security)
        var lookup = query(account: account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
        #else
        return nil
        #endif
    }, write: { data in
        #if canImport(Security)
        let query = query(account: account)
        guard let data else { SecItemDelete(query as CFDictionary); return }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        #endif
    }) }

    #if canImport(Security)
    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Plush.NetMirrorSession",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    #endif
}
