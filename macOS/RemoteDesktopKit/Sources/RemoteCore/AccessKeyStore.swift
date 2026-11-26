import Foundation
import Security

public struct AccessKeyStore: Sendable {
    private let service: String

    public init(for role: Device.Role) {
        service = "com.dkeepersun.macdesktop.\(role.rawValue)"
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accessKey",
        ]
    }

    public func load() -> String {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    public func save(_ key: String) -> Bool {
        let attributes = query
        if key.isEmpty {
            let status = SecItemDelete(attributes as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }

        let data = Data(key.utf8)
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }

        var item = attributes
        item[kSecValueData as String] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            return SecItemUpdate(attributes as CFDictionary, values as CFDictionary) == errSecSuccess
        }
        return added == errSecSuccess
    }
}
