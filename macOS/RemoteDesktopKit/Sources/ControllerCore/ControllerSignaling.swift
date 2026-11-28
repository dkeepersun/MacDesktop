import Foundation
import Network
import RemoteCore

public enum ServerConnectionStatus: Equatable {
    case reconnecting
    case connected(String)
    case failed(ServerConnectionFailure)
}

public enum ServerConnectionFailure: LocalizedError, Equatable {
    case invalidAddress, addressResolution, certificate, accessDenied
    case connectionRefused, timeout, interrupted, replaced
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "服务器地址无效"
        case .addressResolution: "地址解析失败"
        case .certificate: "证书验证失败"
        case .accessDenied: "访问密钥无效"
        case .connectionRefused: "Go 服务拒绝连接"
        case .timeout: "连接超时"
        case .interrupted: "网络连接已中断"
        case .replaced: "控制端已在另一处连接"
        case let .other(reason): reason
        }
    }

    init(_ error: any Error) {
        switch error as? SignalingExit {
        case .accessDenied: self = .accessDenied
        case .replaced: self = .replaced
        case nil:
            switch error as? NWError {
            case .dns: self = .addressResolution
            case .tls: self = .certificate
            case .posix(.ECONNREFUSED): self = .connectionRefused
            case .posix(.ETIMEDOUT): self = .timeout
            default: self = error is CancellationError ? .interrupted : .other(error.localizedDescription)
            }
        }
    }
}

public enum ControllerSignaling {
    public static func registration(name: String, installationID: String, accessKey: String? = nil) -> SignalingMessage {
        SignalingMessage(.registerController(name: name, installationID: installationID, accessKey: accessKey))
    }
}
