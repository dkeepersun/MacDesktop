import Foundation

/// An account on the Go service (ADR 0004). The host and controller sign in with one to get a device credential.
public struct Account: Codable, Equatable, Sendable {
    public let id: String
    public let email: String
    public let owner: Bool

    public init(id: String, email: String, owner: Bool) {
        self.id = id
        self.email = email
        self.owner = owner
    }
}

/// The device that signs in, sent with a login so the Go service can issue it a device credential.
public struct AccountDevice: Codable, Equatable, Sendable {
    public let role: Device.Role
    public let installationID: String
    public let name: String

    public init(role: Device.Role, installationID: String, name: String) {
        self.role = role
        self.installationID = installationID
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case role, name
        case installationID = "installationId"
    }
}

/// A successful login: the account and the device credential the Go service issued for this installation.
public struct SignedInAccount: Equatable, Sendable {
    public let account: Account
    public let deviceCredential: String

    public init(account: Account, deviceCredential: String) {
        self.account = account
        self.deviceCredential = deviceCredential
    }
}

/// Why an account request failed, in terms the sign-in screens can show (`protocol/accounts`, docs/ARCHITECTURE.md「账号接口」).
public enum AccountError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidEmail
    case weakPassword
    case invalidDevice
    case deviceInUse
    case emailTaken
    case inviteRequired
    case inviteInvalid
    case invalidCredentials
    case tooManyAttempts(retryAfterSeconds: Int?)
    case invalidServerAddress
    /// The Go service has no account API yet: it predates DKS-261.
    case accountsUnsupported
    case unexpectedResponse(status: Int)
    case network(String)

    public var message: String {
        switch self {
        case .invalidRequest, .unexpectedResponse: "Go 服务返回了无法识别的结果，请确认主机、控制端和 Go 服务都是最新版本。"
        case .invalidEmail: "邮箱格式不对。"
        case .weakPassword: "密码至少 8 个字符，最多 72 字节。"
        case .invalidDevice: "这台设备的信息不完整，请重新启动 App 再试。"
        case .deviceInUse: "这台设备已登录在另一个账号下。请机主先在管理台移除它。"
        case .emailTaken: "这个邮箱已经注册过了，请直接登录。"
        case .inviteRequired: "注册需要邀请码。Go 服务上还没有账号时，填机主设置码。"
        case .inviteInvalid: "邀请码不对、已用过或已过期。"
        case .invalidCredentials: "邮箱或密码不对。"
        case let .tooManyAttempts(seconds):
            if let seconds { "尝试次数过多，请 \(max(1, (seconds + 59) / 60)) 分钟后再试。" } else { "尝试次数过多，请稍后再试。" }
        case .invalidServerAddress: "Go 服务地址不对。"
        case .accountsUnsupported: "这台 Go 服务还不支持账号登录，请机主先升级 Go 服务。升级前可以继续用访问密钥连接。"
        case let .network(description): "连不上 Go 服务：\(description)"
        }
    }
}

/// Sends one HTTP request. Tests replace the network with a fake.
public protocol AccountTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionAccountTransport: AccountTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// Registers and signs in through the Go service's account API (`POST /api/accounts/register`, `/login`).
public struct AccountClient: Sendable {
    private let serverAddress: String
    private let transport: any AccountTransport

    public init(serverAddress: String, transport: any AccountTransport = URLSessionAccountTransport()) {
        self.serverAddress = serverAddress
        self.transport = transport
    }

    /// Creates an account. The first account on the server becomes the owner and needs the owner setup
    /// code as `inviteCode`; every later one needs an invite code from the admin console.
    public func register(email: String, password: String, inviteCode: String = "") async throws(AccountError) -> Account {
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = RegisterRequest(email: email, password: password, inviteCode: code.isEmpty ? nil : code)
        let response: RegisterResponse = try await post("register", body: body, success: 201)
        return response.account
    }

    /// Signs this device in and returns the device credential to keep in the keychain.
    public func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        let body = LoginRequest(email: email, password: password, device: device)
        let response: LoginResponse = try await post("login", body: body, success: 200)
        guard !response.deviceCredential.isEmpty else { throw .unexpectedResponse(status: 200) }
        return SignedInAccount(account: response.account, deviceCredential: response.deviceCredential)
    }

    /// The account API endpoint on the same host as the signaling WebSocket.
    package static func accountsURL(for serverAddress: String, operation: String) -> URL? {
        guard let webSocket = ServerAddress.webSocketURL(for: serverAddress),
              var components = URLComponents(url: webSocket, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "wss" ? "https" : "http"
        components.path = "/api/accounts/" + operation
        return components.url
    }

    private func post<Body: Encodable, Response: Decodable>(
        _ operation: String, body: Body, success: Int
    ) async throws(AccountError) -> Response {
        guard let url = Self.accountsURL(for: serverAddress, operation: operation) else { throw .invalidServerAddress }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw .invalidRequest
        }

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError {
            throw .network(error.localizedDescription)
        } catch {
            throw .network(String(describing: error))
        }

        guard response.statusCode == success else { throw Self.error(status: response.statusCode, data: data, response: response) }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw .unexpectedResponse(status: response.statusCode)
        }
    }

    private static func error(status: Int, data: Data, response: HTTPURLResponse) -> AccountError {
        let code = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.error
        switch code {
        case "invalidRequest": return .invalidRequest
        case "invalidEmail": return .invalidEmail
        case "weakPassword": return .weakPassword
        case "invalidDevice": return .invalidDevice
        case "deviceInUse": return .deviceInUse
        case "emailTaken": return .emailTaken
        case "inviteRequired": return .inviteRequired
        case "inviteInvalid": return .inviteInvalid
        case "invalidCredentials": return .invalidCredentials
        case "tooManyAttempts":
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            return .tooManyAttempts(retryAfterSeconds: retryAfter)
        default:
            // A Go service without the account API answers its catch-all 404 page.
            return code == nil && status == 404 ? .accountsUnsupported : .unexpectedResponse(status: status)
        }
    }
}

private struct RegisterRequest: Encodable {
    let email: String
    let password: String
    let inviteCode: String?
}

private struct RegisterResponse: Decodable {
    let account: Account
}

private struct LoginRequest: Encodable {
    let email: String
    let password: String
    let device: AccountDevice
}

private struct LoginResponse: Decodable {
    let account: Account
    let deviceCredential: String
}

private struct ErrorResponse: Decodable {
    let error: String
}
