import Foundation
import RemoteCore
import Testing

private final class NoCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?

    init(_ stored: StoredDeviceCredential? = nil) {
        self.stored = stored
    }

    func load() -> StoredDeviceCredential? { lock.withLock { stored } }
    func save(_ credential: StoredDeviceCredential) -> Bool {
        lock.withLock { stored = credential }
        return true
    }
    func clear() -> Bool {
        lock.withLock { stored = nil }
        return true
    }
}

private struct SignedInService: AccountService {
    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        SignedInAccount(account: Account(id: "A", email: email), deviceCredential: "credential-1")
    }
}

private let controllerDevice = AccountDevice(role: .controller, installationID: "controller-1", name: "MacBook")
private let server = "https://desktop.example:9443"

@MainActor private func makeSignIn(
    shareCodes: MemoryShareCodeStore<StoredShareCode> = MemoryShareCodeStore(), serverAddress: String = server,
    credentials: NoCredentialStorage = NoCredentialStorage()
) -> AccountSignIn {
    AccountSignIn(device: controllerDevice, serverAddress: serverAddress, storage: credentials,
                  shareCodes: shareCodes, makeService: { _ in SignedInService() })
}

@Test @MainActor func aCredentialFromAnotherGoServiceDoesNotHideTheShareCode() {
    // Signed in on another Go service once, then given a share code for this one.
    let credentials = NoCredentialStorage(StoredDeviceCredential(
        credential: "credential-1", accountID: "A", email: "owner@example.com", serverAddress: "https://other.example:9443"
    ))
    let codes = MemoryShareCodeStore<StoredShareCode>()
    let signIn = makeSignIn(shareCodes: codes, credentials: credentials)
    #expect(signIn.state == .signedOut(reason: "Go 服务地址变了，请重新登录。"))
    #expect(signIn.useShareCode("7K3M-Q9TD-2XWB"))

    let restarted = makeSignIn(shareCodes: codes, credentials: credentials)
    #expect(restarted.registrationAuthorization == .shareCode("7K3M-Q9TD-2XWB"))
    // On the other Go service the account still counts.
    let elsewhere = makeSignIn(shareCodes: codes, serverAddress: "https://other.example:9443", credentials: credentials)
    #expect(elsewhere.registrationAuthorization == .deviceCredential("credential-1"))
}

@Test func shareCodesAreTypedTheSameWayTheGoServiceReadsThem() {
    #expect(ShareCode.formatted("7k3m q9td 2xwb") == "7K3M-Q9TD-2XWB")
    #expect(ShareCode.formatted("7K3M-Q9TD-2XWB") == "7K3M-Q9TD-2XWB")
    // I, L and O read as 1, 1 and 0, like Crockford's base32 and the Go service.
    #expect(ShareCode.normalized("o1il-2345-6789") == "011123456789")
    for input in ["", "7K3M-Q9TD-2XW", "7K3M-Q9TD-2XWBB", "7K3M-Q9TD-2XWU", "7K3M_Q9TD_2XWB"] {
        #expect(ShareCode.normalized(input) == nil, "\(input)")
    }
}

@Test @MainActor func aShareCodeIsKeptAndRegisteredWithInsteadOfAnAccount() {
    let codes = MemoryShareCodeStore<StoredShareCode>()
    let signIn = makeSignIn(shareCodes: codes)
    #expect(signIn.acceptsShareCodes)
    #expect(signIn.useShareCode("7k3m q9td 2xwb"))
    #expect(signIn.registrationAuthorization == .shareCode("7K3M-Q9TD-2XWB"))
    #expect(signIn.credential == nil)

    let restarted = makeSignIn(shareCodes: codes)
    #expect(restarted.state == .usingShareCode(StoredShareCode(code: "7K3M-Q9TD-2XWB", serverAddress: server)))
}

@Test @MainActor func aMistypedShareCodeIsNotKept() {
    let codes = MemoryShareCodeStore<StoredShareCode>()
    let signIn = makeSignIn(shareCodes: codes)
    #expect(!signIn.useShareCode("7K3M-Q9TD"))
    #expect(signIn.state == .signedOut(reason: "分享码是 12 位字母和数字，例如 7K3M-Q9TD-2XWB。"))
    #expect(codes.load() == nil)
}

@Test @MainActor func aShareCodeThatEndedIsForgottenWithTheGoServicesReason() {
    let codes = MemoryShareCodeStore<StoredShareCode>()
    let signIn = makeSignIn(shareCodes: codes)
    signIn.useShareCode("7K3M-Q9TD-2XWB")
    signIn.shareCodeEnded(reason: "主机已更换分享码")
    #expect(signIn.state == .signedOut(reason: "主机已更换分享码"))
    #expect(signIn.registrationAuthorization == nil)
    #expect(codes.load() == nil)
}

@Test @MainActor func signingInToAnAccountReplacesTheShareCode() async {
    let codes = MemoryShareCodeStore<StoredShareCode>()
    let signIn = makeSignIn(shareCodes: codes)
    signIn.useShareCode("7K3M-Q9TD-2XWB")
    await signIn.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(signIn.registrationAuthorization == .deviceCredential("credential-1"))
    #expect(codes.load() == nil)
}

@Test @MainActor func aShareCodeOnlyCountsOnItsOwnGoService() {
    let codes = MemoryShareCodeStore<StoredShareCode>()
    makeSignIn(shareCodes: codes).useShareCode("7K3M-Q9TD-2XWB")
    let signIn = makeSignIn(shareCodes: codes, serverAddress: "https://other.example:9443")
    #expect(signIn.registrationAuthorization == nil)
    #expect(signIn.state == .signedOut(reason: "Go 服务地址变了，分享码只能用在原来的 Go 服务上。"))
    signIn.serverAddressChanged(to: server)
    #expect(signIn.registrationAuthorization == .shareCode("7K3M-Q9TD-2XWB"))
}

@Test @MainActor func aHostsSignInTakesNoShareCodes() {
    let signIn = AccountSignIn(device: controllerDevice, serverAddress: server, storage: NoCredentialStorage())
    #expect(!signIn.acceptsShareCodes)
    #expect(!signIn.useShareCode("7K3M-Q9TD-2XWB"))
    #expect(signIn.state == .signedOut(reason: nil))
}

@Test func shareCodeRegistrationCarriesTheCodeAndNoCredential() throws {
    let message = SignalingMessage(.registerController(name: "Guest MacBook", installationID: "guest-1"),
                                   sessionResume: SessionResume(), shareCode: "7K3M-Q9TD-2XWB")
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
    #expect(json?["shareCode"] as? String == "7K3M-Q9TD-2XWB")
    #expect(json?.keys.contains("deviceCredential") == false)
    // Only registrations carry it.
    let request = SignalingMessage(.sessionRequest(hostInstallationID: "host-1"), shareCode: "7K3M-Q9TD-2XWB")
    let requestJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
    #expect(requestJSON?.keys.contains("shareCode") == false)
}
