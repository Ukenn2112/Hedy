import Foundation
import Security

/// The pairing in the Keychain, in an access group shared by the app and its extensions.
/// Readable after first unlock so pushes can be decrypted on a locked phone.
public enum SharedPairing {
    /// The Keychain item's service name: private to the access group, so the same in
    /// every build of Hedy (kept as first released, so existing pairings stay readable).
    static let service = "com.meikenn.hedy.pairing"

    /// `<team prefix>.<app bundle id>`, from the `HedyKeychainGroup` Info.plist key of the
    /// app and each extension.
    static var accessGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "HedyKeychainGroup") as? String
    }

    static func query() -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let g = accessGroup { q[kSecAttrAccessGroup as String] = g }
        return q
    }

    public static func load() -> Pairing? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: d)
    }

    public static func save(_ p: Pairing) {
        delete()
        var q = query()
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecValueData as String] = try! JSONEncoder().encode(p)
        SecItemAdd(q as CFDictionary, nil)
    }

    public static func delete() {
        SecItemDelete(query() as CFDictionary)
    }
}
