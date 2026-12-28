import Foundation
import RemoteCore
import Testing

private final class MemoryCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?
    var failSaves = false

    init(_ stored: StoredDeviceCredential? = nil) {
        self.stored = stored
    }

    var current: StoredDeviceCredential? {
        lock.withLock { stored }
    }

    func load() -> StoredDeviceCredential? {
        lock.withLock { stored }
    }

    func save(_ credential: StoredDeviceCredential) -> Bool {
        lock.withLock {
            if failSaves { return false }
            stored = credential
            return true
        }
    }

    func clear() -> Bool {
        lock.withLock { stored = nil }
        return true
    }
}

/// Records calls and answers with fixed results. `gate` lets a test hold a login until it decides to finish it.
private final class FakeAccountService: AccountService, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var loginResult: Result<SignedInAccount, AccountError> = .success(SignedInAccount(
        account: Account(id: "A", email: "owner@example.com"), deviceCredential: "credential-1"
    ))
    var gate: AsyncStream<Void>?

    var recorded: [String] {
        lock.withLock { calls }
    }

    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        lock.withLock { calls.append("login \(email) \(device.role.rawValue) \(device.installationID)") }
        if let gate { for await _ in gate { break } }
        return try loginResult.get()
    }
}

private let hostDevice = AccountDevice(role: .host, installationID: "host-1", name: "Mac mini")
private let server = "https://desktop.example:9443"

@MainActor private func makeSignIn(
    storage: MemoryCredentialStorage = MemoryCredentialStorage(), service: FakeAccountService = FakeAccountService(),
    serverAddress: String = server
) -> AccountSignIn {
    AccountSignIn(device: hostDevice, serverAddress: serverAddress, storage: storage, makeService: { _ in service })
}

@Test @MainActor private func signingInStoresTheCredentialAndARestartStaysSignedIn() async {
    let storage = MemoryCredentialStorage()
    let service = FakeAccountService()
    let signIn = makeSignIn(storage: storage, service: service)
    #expect(signIn.state == .signedOut(reason: nil))

    await signIn.signIn(email: "owner@example.com", password: "owner password")

    let expected = StoredDeviceCredential(credential: "credential-1", accountID: "A", email: "owner@example.com", serverAddress: server)
    #expect(signIn.state == .signedIn(expected))
    #expect(signIn.credential == expected)
    #expect(storage.current == expected)
    #expect(service.recorded == ["login owner@example.com host host-1"])

    // A new launch reads the keychain and does not ask to sign in again.
    let restarted = makeSignIn(storage: storage, service: FakeAccountService())
    #expect(restarted.state == .signedIn(expected))
}

@Test @MainActor private func failuresShowTheReasonAndStoreNothing() async {
    let storage = MemoryCredentialStorage()
    let service = FakeAccountService()
    service.loginResult = .failure(.invalidCredentials)
    let signIn = makeSignIn(storage: storage, service: service)
    await signIn.signIn(email: "owner@example.com", password: "wrong password")
    #expect(signIn.state == .signedOut(reason: AccountError.invalidCredentials.message))
    #expect(storage.current == nil)
}

@Test(arguments: [
    (Device.Role.host, 500, #"{"error":"internalError"}"#),
    (.controller, 502, "<html>Bad Gateway</html>"),
    (.controller, 599, #"{"error":"invalidCredentials"}"#),
])
@MainActor private func serverErrorsTellTheUserToRetryOrContactTheAdmin(
    role: Device.Role, status: Int, body: String
) async {
    let device = AccountDevice(role: role, installationID: "test-device", name: "Test Mac")
    let transport = FakeAccountTransport(status: status, body: Data(body.utf8))
    let storage = MemoryCredentialStorage()
    let signIn = AccountSignIn(device: device, serverAddress: server, storage: storage) { address in
        AccountClient(serverAddress: address, transport: transport)
    }

    await signIn.signIn(email: "owner@example.com", password: "owner password")

    #expect(signIn.state == .signedOut(reason: "Go 服务内部错误，请稍后再试或联系管理员。"))
    #expect(storage.current == nil)
}

@Test @MainActor private func aKeychainFailureIsReportedInsteadOfPretendingToBeSignedIn() async {
    let storage = MemoryCredentialStorage()
    storage.failSaves = true
    let signIn = makeSignIn(storage: storage)
    await signIn.signIn(email: "owner@example.com", password: "owner password")
    guard case let .signedOut(reason?) = signIn.state else {
        Issue.record("state \(signIn.state)")
        return
    }
    #expect(reason.contains("钥匙串"))
}

@Test @MainActor private func signingOutAndRejectedCredentialsForgetTheCredential() async {
    let stored = StoredDeviceCredential(credential: "old", accountID: "A", email: "owner@example.com", serverAddress: server)
    let storage = MemoryCredentialStorage(stored)
    let signIn = makeSignIn(storage: storage)
    #expect(signIn.state == .signedIn(stored))

    signIn.credentialRejected()
    #expect(storage.current == nil)
    guard case .signedOut(reason: .some) = signIn.state else {
        Issue.record("a rejected credential must explain why: \(signIn.state)")
        return
    }
    #expect(signIn.credential == nil)

    await signIn.signIn(email: "owner@example.com", password: "owner password")
    signIn.signOut()
    #expect(signIn.state == .signedOut(reason: nil))
    #expect(storage.current == nil)
}

@Test @MainActor private func aCredentialFromAnotherServerDoesNotCount() {
    let stored = StoredDeviceCredential(credential: "old", accountID: "A", email: "owner@example.com",
                                        serverAddress: "https://old.example:9443")
    let signIn = makeSignIn(storage: MemoryCredentialStorage(stored))
    #expect(signIn.state == .signedOut(reason: "Go 服务地址变了，请重新登录。"))

    signIn.serverAddressChanged(to: " wss://old.example:9443 ")
    #expect(signIn.state == .signedIn(stored))
    signIn.serverAddressChanged(to: server)
    #expect(signIn.credential == nil)
}

@Test @MainActor private func aSecondSubmitWhileWorkingIsIgnored() async {
    let service = FakeAccountService()
    let (gate, release) = AsyncStream<Void>.makeStream()
    service.gate = gate
    let signIn = makeSignIn(service: service)

    let first = Task { await signIn.signIn(email: "owner@example.com", password: "owner password") }
    while service.recorded.isEmpty { await Task.yield() }
    #expect(signIn.isWorking)
    await signIn.signIn(email: "owner@example.com", password: "owner password")
    #expect(service.recorded.count == 1)

    release.yield()
    await first.value
    #expect(signIn.credential != nil)
}

@Test @MainActor private func aCredentialIssuedForTheOldServerIsNotUsedAfterTheAddressChanges() async {
    let storage = MemoryCredentialStorage()
    let service = FakeAccountService()
    let (gate, release) = AsyncStream<Void>.makeStream()
    service.gate = gate
    let signIn = makeSignIn(storage: storage, service: service)

    let pending = Task { await signIn.signIn(email: "owner@example.com", password: "owner password") }
    while service.recorded.isEmpty { await Task.yield() }
    signIn.serverAddressChanged(to: "https://new.example:9443")
    release.yield()
    await pending.value

    #expect(signIn.state == .signedOut(reason: "Go 服务地址变了，请重新登录。"))
    #expect(storage.current?.serverAddress == server)
}

/// The collapsed sign-in form names a Go service address the user typed, so it is never hidden (DKS-542).
@Test private func theCollapsedFormShowsOnlyATypedServerAddress() {
    #expect(AccountSignInForm.serverAddressNote(override: "") == nil)
    #expect(AccountSignInForm.serverAddressNote(override: " \n ") == nil)
    #expect(AccountSignInForm.serverAddressNote(override: " https://go.example.com:9443 ") ==
            "Go 服务：https://go.example.com:9443")
    #expect(AccountSignInForm.serverAddressNote(override: "192.168.1.10:8080") == "Go 服务：192.168.1.10:8080")
}
