import Foundation
import Observation

/// Registers and signs in with the Go service. `AccountClient` is the real one; tests use a fake.
public protocol AccountService: Sendable {
    func register(email: String, password: String, inviteCode: String) async throws(AccountError) -> Account
    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount
}

extension AccountClient: AccountService {}

/// Whether this host or controller is signed in to an account, shared by the host's setup window (D-08)
/// and the controller's sign-in screen (D-09). The device credential lives in `DeviceCredentialStorage`;
/// a stored credential for another server does not count, so changing the server address asks for a new sign-in.
@MainActor @Observable public final class AccountSignIn {
    public enum State: Equatable, Sendable {
        /// Not signed in. `reason` explains why, when there is something to say (a failed attempt, a removed device).
        case signedOut(reason: String?)
        case working
        case signedIn(StoredDeviceCredential)
    }

    public private(set) var state: State

    private let device: AccountDevice
    private let storage: any DeviceCredentialStorage
    private let makeService: @Sendable (String) -> any AccountService
    private var serverAddress: String

    public init(
        device: AccountDevice,
        serverAddress: String,
        storage: any DeviceCredentialStorage,
        makeService: @escaping @Sendable (String) -> any AccountService = { AccountClient(serverAddress: $0) }
    ) {
        self.device = device
        self.serverAddress = serverAddress
        self.storage = storage
        self.makeService = makeService
        state = Self.restoredState(storage.load(), serverAddress: serverAddress)
    }

    /// The device credential to register with, while signed in.
    public var credential: StoredDeviceCredential? {
        if case let .signedIn(credential) = state { credential } else { nil }
    }

    public var isWorking: Bool {
        state == .working
    }

    public func signIn(email: String, password: String) async {
        guard begin() else { return }
        await finishSignIn(email: email, password: password)
    }

    /// Creates the account, then signs in with it. `inviteCode` is an invite from the admin console,
    /// or the owner setup code when the server has no account yet.
    public func register(email: String, password: String, inviteCode: String) async {
        guard begin() else { return }
        do {
            _ = try await makeService(serverAddress).register(email: email, password: password, inviteCode: inviteCode)
        } catch {
            state = .signedOut(reason: error.message)
            return
        }
        await finishSignIn(email: email, password: password)
    }

    /// Signs this device out and forgets its credential.
    public func signOut() {
        storage.clear()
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
        state = Self.restoredState(storage.load(), serverAddress: address)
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
            // The server address may have changed while signing in; the new credential belongs to the old one.
            state = Self.restoredState(stored, serverAddress: serverAddress)
        } catch {
            state = .signedOut(reason: error.message)
        }
    }

    private static func restoredState(_ stored: StoredDeviceCredential?, serverAddress: String) -> State {
        guard let stored else { return .signedOut(reason: nil) }
        guard stored.belongs(to: serverAddress) else {
            return .signedOut(reason: "Go 服务地址变了，请重新登录。")
        }
        return .signedIn(stored)
    }
}
