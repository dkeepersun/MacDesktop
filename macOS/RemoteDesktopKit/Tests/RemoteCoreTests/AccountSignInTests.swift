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
    var registerResult: Result<Account, AccountError> = .success(Account(id: "A", email: "owner@example.com", owner: true))
    var loginResult: Result<SignedInAccount, AccountError> = .success(SignedInAccount(
        account: Account(id: "A", email: "owner@example.com", owner: true), deviceCredential: "credential-1"
    ))
    var gate: AsyncStream<Void>?

    var recorded: [String] {
        lock.withLock { calls }
    }

    func register(email: String, password: String, inviteCode: String) async throws(AccountError) -> Account {
        lock.withLock { calls.append("register \(email) \(inviteCode)") }
        return try registerResult.get()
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

@Test @MainActor private func registeringSignsInWithTheNewAccount() async {
    let storage = MemoryCredentialStorage()
    let service = FakeAccountService()
    let signIn = makeSignIn(storage: storage, service: service)

    await signIn.register(email: "owner@example.com", password: "owner password", inviteCode: "SETUPCODE")

    #expect(service.recorded == ["register owner@example.com SETUPCODE", "login owner@example.com host host-1"])
    #expect(signIn.credential?.credential == "credential-1")
}

@Test @MainActor private func failuresShowTheReasonAndStoreNothing() async {
    let storage = MemoryCredentialStorage()
    let service = FakeAccountService()
    service.loginResult = .failure(.invalidCredentials)
    let signIn = makeSignIn(storage: storage, service: service)
    await signIn.signIn(email: "owner@example.com", password: "wrong password")
    #expect(signIn.state == .signedOut(reason: AccountError.invalidCredentials.message))
    #expect(storage.current == nil)

    service.registerResult = .failure(.inviteRequired)
    await signIn.register(email: "friend@example.com", password: "friend password", inviteCode: "")
    #expect(signIn.state == .signedOut(reason: AccountError.inviteRequired.message))
    #expect(service.recorded.last == "register friend@example.com ", "a failed registration must not try to sign in")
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
    await signIn.register(email: "x@example.com", password: "long enough", inviteCode: "code")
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
