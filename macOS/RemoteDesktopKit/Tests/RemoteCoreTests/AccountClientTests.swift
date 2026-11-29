import Foundation
@testable import RemoteCore
import Testing

private func accountFixture(_ name: String) throws -> Data {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }
    return try Data(contentsOf: repository.appending(path: "protocol/accounts/\(name)"))
}

private func jsonObject(_ data: Data) throws -> NSDictionary {
    try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
}

/// Answers every request with one canned response and records what was sent.
private final class FakeAccountTransport: AccountTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let status: Int
    private let body: Data
    private let headers: [String: String]
    private let failure: (any Error)?

    init(status: Int = 200, body: Data = Data(), headers: [String: String] = [:], failure: (any Error)? = nil) {
        self.status = status
        self.body = body
        self.headers = headers
        self.failure = failure
    }

    var requests: [URLRequest] {
        lock.withLock { recorded }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        if let failure { throw failure }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (body, response)
    }
}

private let controllerDevice = AccountDevice(role: .controller, installationID: "controller-1", name: "MacBook Air")

@Test private func loginSendsTheFixtureShapeAndReturnsTheDeviceCredential() async throws {
    let transport = FakeAccountTransport(body: try accountFixture("login-response.json"))
    let client = AccountClient(serverAddress: "https://desktop.example:9443", transport: transport)

    let signedIn = try await client.login(email: "Friend@Example.com", password: "correct horse battery", device: controllerDevice)

    #expect(signedIn == SignedInAccount(
        account: Account(id: "ACCOUNTID", email: "friend@example.com", owner: false),
        deviceCredential: "DEVICECREDENTIALISSUEDBYTHEGOSERVICE"
    ))
    let request = try #require(transport.requests.first)
    #expect(request.url?.absoluteString == "https://desktop.example:9443/api/accounts/login")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(try jsonObject(#require(request.httpBody)) == jsonObject(accountFixture("login-request.json")))
}

@Test private func registerSendsTheInviteCodeOnlyWhenThereIsOne() async throws {
    let transport = FakeAccountTransport(status: 201, body: try accountFixture("register-response.json"))
    let client = AccountClient(serverAddress: "desktop.example:9443", transport: transport)

    let account = try await client.register(email: "friend@example.com", password: "correct horse battery",
                                            inviteCode: " INVITECODEFROMTHEADMINCONSOLE ")
    #expect(account == Account(id: "ACCOUNTID", email: "friend@example.com", owner: false))
    _ = try await client.register(email: "owner@example.com", password: "owner password", inviteCode: "  ")

    let requests = transport.requests
    #expect(requests.first?.url?.absoluteString == "http://desktop.example:9443/api/accounts/register")
    #expect(try jsonObject(#require(requests.first?.httpBody)) == jsonObject(accountFixture("register-request.json")))
    let withoutInvite = try jsonObject(#require(requests.last?.httpBody))
    #expect(withoutInvite["inviteCode"] == nil)
    #expect(Set(withoutInvite.allKeys.compactMap { $0 as? String }) == ["email", "password"])
}

@Test(arguments: [
    ("invalidRequest", 400, AccountError.invalidRequest),
    ("invalidEmail", 400, .invalidEmail),
    ("weakPassword", 400, .weakPassword),
    ("invalidDevice", 400, .invalidDevice),
    ("deviceInUse", 409, .deviceInUse),
    ("emailTaken", 409, .emailTaken),
    ("inviteRequired", 403, .inviteRequired),
    ("inviteInvalid", 403, .inviteInvalid),
    ("invalidCredentials", 401, .invalidCredentials),
    ("somethingNew", 418, .unexpectedResponse(status: 418)),
])
private func mapsEveryServerErrorCode(code: String, status: Int, expected: AccountError) async throws {
    let transport = FakeAccountTransport(status: status, body: Data(#"{"error":"\#(code)"}"#.utf8))
    let client = AccountClient(serverAddress: "https://desktop.example:9443", transport: transport)
    await #expect(throws: expected) {
        try await client.login(email: "owner@example.com", password: "owner password", device: controllerDevice)
    }
    #expect(!expected.message.isEmpty)
}

@Test private func theInvalidCredentialsFixtureMapsToItsError() async throws {
    let transport = FakeAccountTransport(status: 401, body: try accountFixture("error-invalid-credentials.json"))
    await #expect(throws: AccountError.invalidCredentials) {
        try await AccountClient(serverAddress: "desktop.example", transport: transport)
            .login(email: "owner@example.com", password: "wrong password", device: controllerDevice)
    }
}

@Test private func tooManyAttemptsCarriesRetryAfter() async throws {
    let body = Data(#"{"error":"tooManyAttempts"}"#.utf8)
    let limited = FakeAccountTransport(status: 429, body: body, headers: ["Retry-After": "601"])
    await #expect(throws: AccountError.tooManyAttempts(retryAfterSeconds: 601)) {
        try await AccountClient(serverAddress: "desktop.example", transport: limited)
            .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
    }
    #expect(AccountError.tooManyAttempts(retryAfterSeconds: 601).message.contains("11 分钟"))
    #expect(AccountError.tooManyAttempts(retryAfterSeconds: nil).message == "尝试次数过多，请稍后再试。")
}

@Test private func unreadableResponsesAndNetworkFailuresAreReported() async throws {
    let html = FakeAccountTransport(status: 502, body: Data("<html>Bad Gateway</html>".utf8))
    await #expect(throws: AccountError.unexpectedResponse(status: 502)) {
        try await AccountClient(serverAddress: "desktop.example", transport: html)
            .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
    }
    let missingCredential = FakeAccountTransport(body: Data(#"{"account":{"id":"A","email":"a@example.com","owner":true},"deviceCredential":""}"#.utf8))
    await #expect(throws: AccountError.unexpectedResponse(status: 200)) {
        try await AccountClient(serverAddress: "desktop.example", transport: missingCredential)
            .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
    }
    let offline = FakeAccountTransport(failure: URLError(.cannotConnectToHost))
    do {
        _ = try await AccountClient(serverAddress: "desktop.example", transport: offline)
            .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
        Issue.record("an unreachable server did not throw")
    } catch {
        guard case .network = error else { Issue.record("unexpected error \(error)"); return }
    }
}

@Test private func aGoServiceWithoutTheAccountAPIIsReportedAsUnsupported() async throws {
    let old = FakeAccountTransport(status: 404, body: Data("404 page not found\n".utf8))
    await #expect(throws: AccountError.accountsUnsupported) {
        try await AccountClient(serverAddress: "desktop.example", transport: old)
            .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
    }
    #expect(AccountError.accountsUnsupported.message.contains("升级 Go 服务"))
}

@Test(arguments: [
    ("desktop.example:9443", "http://desktop.example:9443/api/accounts/login"),
    ("https://desktop.example:9443", "https://desktop.example:9443/api/accounts/login"),
    ("wss://desktop.example:9443/ws?x=1", "https://desktop.example:9443/api/accounts/login"),
    ("ws://192.168.1.10:8080", "http://192.168.1.10:8080/api/accounts/login"),
    (" http://localhost:8080/ ", "http://localhost:8080/api/accounts/login"),
])
private func buildsTheAccountURLFromTheServerAddress(address: String, expected: String) {
    #expect(AccountClient.accountsURL(for: address, operation: "login")?.absoluteString == expected)
}

@Test private func refusesAnUnusableServerAddressWithoutSending() async {
    let transport = FakeAccountTransport()
    for address in ["", "ftp://desktop.example", "://"] {
        await #expect(throws: AccountError.invalidServerAddress) {
            try await AccountClient(serverAddress: address, transport: transport)
                .login(email: "owner@example.com", password: "owner password", device: controllerDevice)
        }
    }
    #expect(transport.requests.isEmpty)
}

@Test private func storedCredentialRoundTripsAndBelongsToItsServer() throws {
    let signedIn = SignedInAccount(account: Account(id: "A", email: "owner@example.com", owner: true), deviceCredential: "secret")
    let stored = StoredDeviceCredential(signedIn, serverAddress: "https://desktop.example:9443")
    let decoded = try JSONDecoder().decode(StoredDeviceCredential.self, from: JSONEncoder().encode(stored))
    #expect(decoded == stored)
    #expect(Set(try jsonObject(JSONEncoder().encode(stored)).allKeys.compactMap { $0 as? String }) ==
            ["credential", "accountId", "email", "serverAddress"])
    #expect(stored.belongs(to: " wss://desktop.example:9443 "))
    #expect(stored.belongs(to: "https://desktop.example:9443/"))
    #expect(!stored.belongs(to: "https://other.example:9443"))
    #expect(!stored.belongs(to: "http://desktop.example:9443"))
}
