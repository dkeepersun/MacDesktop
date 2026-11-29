import Foundation
import Security

/// The access key that Apps before D-10 kept in the login keychain. Apps since then register only with the
/// device credential of an account, and remove the old item at launch.
public enum LegacyAccessKey {
    @discardableResult public static func remove(for role: Device.Role) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.dkeepersun.macdesktop.\(role.rawValue)",
            kSecAttrAccount as String: "accessKey",
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
