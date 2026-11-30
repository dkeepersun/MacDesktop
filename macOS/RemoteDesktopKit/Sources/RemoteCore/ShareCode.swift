import CryptoKit
import Foundation
import Security

/// A host's share code (DKS-488, ADR 0006): a signed-in user of another account adds it in the controller and can
/// then see and control that one host (DKS-508). The host creates it and can replace it; it does not expire. It is 12
/// characters of Crockford's base32, shown as `XXXX-XXXX-XXXX`.
public enum ShareCode {
    static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// The code as the Go service compares it, or `nil` when the input cannot be one. Accepts any case, hyphens and
    /// spaces, and I, L and O for 1, 1 and 0, the same as the Go service.
    public static func normalized(_ input: String) -> String? {
        var code = ""
        for character in input.uppercased() {
            switch character {
            case "-", " ": continue
            case "I", "L": code.append("1")
            case "O": code.append("0")
            case _ where alphabet.contains(character): code.append(character)
            default: return nil
            }
        }
        return code.count == 12 ? code : nil
    }

    /// The code grouped as `XXXX-XXXX-XXXX`, or `nil` when the input cannot be one.
    public static func formatted(_ input: String) -> String? {
        guard let code = normalized(input) else { return nil }
        let characters = Array(code)
        return [characters[0..<4], characters[4..<8], characters[8..<12]].map { String($0) }.joined(separator: "-")
    }
}

/// The share codes a signed-in controller added hosts of other accounts with (DKS-508), for one sign-in: one device
/// credential of one account on one Go service. The controller sends them again each time it registers; they are
/// dropped when it signs out, and no longer count once the Go service refuses the credential (4007) and the controller
/// signs in again with a new one (DKS-520).
public struct SharedHostCodes: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let code: String
        /// The host the Go service said the code grants; `nil` until it answered.
        public var hostInstallationID: String?

        public init(code: String, hostInstallationID: String? = nil) {
            self.code = code
            self.hostInstallationID = hostInstallationID
        }

        private enum CodingKeys: String, CodingKey {
            case code
            case hostInstallationID = "hostInstallationId"
        }
    }

    public let accountID: String
    public let serverAddress: String
    /// The SHA-256 of the device credential the codes were added with; the credential itself is not stored again.
    let credentialDigest: String
    public var entries: [Entry]

    public init(for credential: StoredDeviceCredential, entries: [Entry] = []) {
        accountID = credential.accountID
        serverAddress = credential.serverAddress
        credentialDigest = Self.digest(credential.credential)
        self.entries = entries
    }

    /// The codes belong to this sign-in: the same device credential, of the same account on the same Go service.
    /// Codes saved before DKS-520 have no credential digest; they no longer load, so a controller adds them again.
    public func belong(to credential: StoredDeviceCredential) -> Bool {
        accountID == credential.accountID && credential.belongs(to: serverAddress)
            && credentialDigest == Self.digest(credential.credential)
    }

    private static func digest(_ credential: String) -> String {
        SHA256.hash(data: Data(credential.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private enum CodingKeys: String, CodingKey {
        case accountID = "accountId"
        case serverAddress, credentialDigest, entries
    }
}

/// What a host keeps of its own share code to show it again: the code and the ID the Go service gave it.
public struct HostShareCode: Codable, Equatable, Sendable {
    public let code: String
    public let codeID: String

    public init(code: String, codeID: String) {
        self.code = code
        self.codeID = codeID
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case codeID = "codeId"
    }
}

/// Keeps one value between launches. The keychain store is used by the apps; tests substitute an in-memory one.
public protocol ShareCodeStorage<Value>: Sendable {
    associatedtype Value: Codable & Sendable
    func load() -> Value?
    @discardableResult func save(_ value: Value) -> Bool
    @discardableResult func clear() -> Bool
}

/// A share code in the login keychain, next to the device credential of the same role. It stays readable after the
/// first unlock following a restart, like the device credential, so an unattended Mac can still show it.
public struct KeychainShareCodeStore<Value: Codable & Sendable>: ShareCodeStorage {
    private let service: String

    public init(for role: Device.Role) {
        service = "com.dkeepersun.macdesktop.\(role.rawValue)"
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "shareCode",
        ]
    }

    public func load() -> Value? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    @discardableResult
    public func save(_ value: Value) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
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

/// Keeps a value in memory, for tests and for builds without a keychain.
public final class MemoryShareCodeStore<Value: Codable & Sendable>: ShareCodeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    public init(_ value: Value? = nil) {
        self.value = value
    }

    public func load() -> Value? {
        lock.withLock { value }
    }

    @discardableResult public func save(_ value: Value) -> Bool {
        lock.withLock { self.value = value }
        return true
    }

    @discardableResult public func clear() -> Bool {
        lock.withLock { value = nil }
        return true
    }
}
