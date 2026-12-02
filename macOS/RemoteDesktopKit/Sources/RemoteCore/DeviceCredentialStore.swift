import Foundation
import Security

/// What a signed-in host or controller keeps between launches: the device credential the Go service issued,
/// and which account and server it belongs to.
public struct StoredDeviceCredential: Codable, Equatable, Sendable {
    public let credential: String
    public let accountID: String
    public let email: String
    public let serverAddress: String

    public init(credential: String, accountID: String, email: String, serverAddress: String) {
        self.credential = credential
        self.accountID = accountID
        self.email = email
        self.serverAddress = serverAddress
    }

    public init(_ signedIn: SignedInAccount, serverAddress: String) {
        self.init(credential: signedIn.deviceCredential, accountID: signedIn.account.id,
                  email: signedIn.account.email, serverAddress: serverAddress)
    }

    /// A credential is only valid on the server that issued it; after the server address changes the device signs in again.
    public func belongs(to serverAddress: String) -> Bool {
        Self.normalized(self.serverAddress) == Self.normalized(serverAddress)
    }

    private static func normalized(_ address: String) -> String {
        ServerAddress.webSocketURL(for: address)?.absoluteString ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum CodingKeys: String, CodingKey {
        case credential, email, serverAddress
        case accountID = "accountId"
    }
}

/// A generic password item in the login keychain that an app writes, named by its service and account. Uninstalling
/// removes each of them (DKS-594, `AppUninstall`).
public struct KeychainItem: Hashable, Sendable {
    public let service: String
    public let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    /// The device credential of `role`.
    public static func deviceCredential(for role: Device.Role) -> Self {
        Self(service: role.bundleIdentifier, account: "deviceCredential")
    }

    /// The host's own share code, or the share codes a controller added hosts of other accounts with.
    public static func shareCode(for role: Device.Role) -> Self {
        Self(service: role.bundleIdentifier, account: "shareCode")
    }

    /// The query that finds this item and no other.
    var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

extension Device.Role {
    /// The app's bundle identifier. It also names the app's keychain service, its preferences and its folders in
    /// `~/Library`.
    public var bundleIdentifier: String { "com.dkeepersun.macdesktop.\(rawValue)" }
}

/// Keeps the device credential. The keychain store is used by the apps; tests substitute an in-memory one.
public protocol DeviceCredentialStorage: Sendable {
    func load() -> StoredDeviceCredential?
    @discardableResult func save(_ credential: StoredDeviceCredential) -> Bool
    @discardableResult func clear() -> Bool
}

/// The device credential in the login keychain, one item per role.
/// It stays readable after the first unlock following a restart, so the unattended host can register on its own.
public struct KeychainDeviceCredentialStore: DeviceCredentialStorage {
    private let item: KeychainItem

    public init(for role: Device.Role) {
        item = .deviceCredential(for: role)
    }

    private var query: [String: Any] { item.query }

    public func load() -> StoredDeviceCredential? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredDeviceCredential.self, from: data)
    }

    @discardableResult
    public func save(_ credential: StoredDeviceCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        let item = query.merging(values) { _, new in new }
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            return SecItemUpdate(query as CFDictionary, values as CFDictionary) == errSecSuccess
        }
        return added == errSecSuccess
    }

    @discardableResult
    public func clear() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
