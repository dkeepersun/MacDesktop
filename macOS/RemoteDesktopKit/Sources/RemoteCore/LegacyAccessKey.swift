import Foundation
import Security

/// The access key that Apps before D-10 kept in the login keychain. Apps since then register only with the
/// device credential of an account, and remove the old item at launch.
public enum LegacyAccessKey {
    public static func remove(for role: Device.Role) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.dkeepersun.macdesktop.\(role.rawValue)",
            kSecAttrAccount as String: "accessKey",
        ]
        SecItemDelete(query as CFDictionary)
    }
}
