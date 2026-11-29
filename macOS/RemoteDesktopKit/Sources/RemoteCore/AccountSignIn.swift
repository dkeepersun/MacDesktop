import Foundation
import Observation

/// Signs in with the Go service. `AccountClient` is the real one; tests use a fake.
public protocol AccountService: Sendable {
    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount
}

extension AccountClient: AccountService {}

/// What a device registers with: the device credential of its account, or, for a controller without an
/// account, a host's share code (DKS-488).
public enum RegistrationAuthorization: Equatable, Sendable {
    case deviceCredential(String)
    case shareCode(String)

    public var deviceCredential: String? {
        if case let .deviceCredential(credential) = self { credential } else { nil }
    }

    public var shareCode: String? {
        if case let .shareCode(code) = self { code } else { nil }
    }
}

/// Whether this host or controller is signed in to an account, shared by the host's setup window (D-08)
/// and the controller's sign-in screen (D-09). The device credential lives in `DeviceCredentialStorage`;
/// a stored credential for another server does not count, so changing the server address asks for a new sign-in.
/// A controller can instead connect with a host's share code (DKS-488), kept in `shareCodes` the same way.
@MainActor @Observable public final class AccountSignIn {
    public enum State: Equatable, Sendable {
        /// Not signed in. `reason` explains why, when there is something to say (a failed attempt, a removed device).
        case signedOut(reason: String?)
        case working
        case signedIn(StoredDeviceCredential)
        /// Not signed in, connecting with a host's share code instead.
        case usingShareCode(StoredShareCode)
    }

    public private(set) var state: State

    private let device: AccountDevice
    private let storage: any DeviceCredentialStorage
    private let shareCodes: (any ShareCodeStorage<StoredShareCode>)?
    private let makeService: @Sendable (String) -> any AccountService
    private var serverAddress: String

    public init(
        device: AccountDevice,
        serverAddress: String,
        storage: any DeviceCredentialStorage,
        shareCodes: (any ShareCodeStorage<StoredShareCode>)? = nil,
        makeService: @escaping @Sendable (String) -> any AccountService = { AccountClient(serverAddress: $0) }
    ) {
        self.device = device
        self.serverAddress = serverAddress
        self.storage = storage
        self.shareCodes = shareCodes
        self.makeService = makeService
        state = Self.restoredState(storage.load(), shareCodes?.load(), serverAddress: serverAddress)
    }

    /// The device credential to register with, while signed in.
    public var credential: StoredDeviceCredential? {
        if case let .signedIn(credential) = state { credential } else { nil }
    }

    /// The share code to register with, while connecting with one instead of an account.
    public var shareCode: StoredShareCode? {
        if case let .usingShareCode(code) = state { code } else { nil }
    }

    /// What to register with: the account's device credential or the share code; `nil` while neither.
    public var registrationAuthorization: RegistrationAuthorization? {
        switch state {
        case let .signedIn(credential): .deviceCredential(credential.credential)
        case let .usingShareCode(code): .shareCode(code.code)
        case .signedOut, .working: nil
        }
    }

    /// Whether this sign-in can connect with a share code: only the controller's can.
    public var acceptsShareCodes: Bool { shareCodes != nil }

    /// Connects with a host's share code instead of an account, and keeps it for the next launch. Returns `false`,
    /// with the reason in the state, when the input cannot be a share code or it cannot be kept.
    @discardableResult
    public func useShareCode(_ input: String) -> Bool {
        guard let shareCodes, state != .working else { return false }
        guard let code = ShareCode.formatted(input) else {
            state = .signedOut(reason: "分享码是 12 位字母和数字，例如 7K3M-Q9TD-2XWB。")
            return false
        }
        let stored = StoredShareCode(code: code, serverAddress: serverAddress)
        guard shareCodes.save(stored) else {
            state = .signedOut(reason: "没能把分享码存进钥匙串。请检查钥匙串访问权限后重试。")
            return false
        }
        state = .usingShareCode(stored)
        return true
    }

    /// The Go service refused the share code, or its host replaced it or is gone: forget it and say why.
    public func shareCodeEnded(reason: String) {
        shareCodes?.clear()
        state = .signedOut(reason: reason)
    }

    public var isWorking: Bool {
        state == .working
    }

    public func signIn(email: String, password: String) async {
        guard begin() else { return }
        await finishSignIn(email: email, password: password)
    }

    /// Signs this device out and forgets its credential, or stops using the share code.
    public func signOut() {
        storage.clear()
        shareCodes?.clear()
        state = .signedOut(reason: nil)
    }

    /// The Go service refused the stored credential (the device was removed, or a password reset revoked it):
    /// forget it so the device asks to sign in instead of reconnecting with it forever.
    public func credentialRejected() {
        storage.clear()
        state = .signedOut(reason: "这台设备的登录已失效，可能已在管理台被移除，或账号密码已重置。请重新登录。")
    }

    /// The server address changed: a credential from the old server no longer counts.
    public func serverAddressChanged(to address: String) {
        serverAddress = address
        guard state != .working else { return }
        state = Self.restoredState(storage.load(), shareCodes?.load(), serverAddress: address)
    }

    private func begin() -> Bool {
        guard state != .working else { return false }
        state = .working
        return true
    }

    private func finishSignIn(email: String, password: String) async {
        let address = serverAddress
        do {
            let signedIn = try await makeService(address).login(email: email, password: password, device: device)
            let stored = StoredDeviceCredential(signedIn, serverAddress: address)
            guard storage.save(stored) else {
                state = .signedOut(reason: "登录成功，但没能把凭证存进钥匙串。请检查钥匙串访问权限后重试。")
                return
            }
            // An account replaces the share code this controller connected with.
            shareCodes?.clear()
            // The server address may have changed while signing in; the new credential belongs to the old one.
            state = Self.restoredState(stored, nil, serverAddress: serverAddress)
        } catch {
            state = .signedOut(reason: error.message)
        }
    }

    private static func restoredState(
        _ stored: StoredDeviceCredential?, _ shareCode: StoredShareCode?, serverAddress: String
    ) -> State {
        // A credential or share code counts only on its own Go service; the one that belongs to this one wins, so a
        // credential from another Go service does not hide the share code typed in for this one.
        if let stored, stored.belongs(to: serverAddress) { return .signedIn(stored) }
        if let shareCode, shareCode.belongs(to: serverAddress) { return .usingShareCode(shareCode) }
        if stored != nil { return .signedOut(reason: "Go 服务地址变了，请重新登录。") }
        if shareCode != nil { return .signedOut(reason: "Go 服务地址变了，分享码只能用在原来的 Go 服务上。") }
        return .signedOut(reason: nil)
    }
}
