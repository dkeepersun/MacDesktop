import Foundation

public enum DisconnectReason: String, Codable, Sendable {
    case peerEnded
    case hostDisconnected
    case controllerDisconnected
    case networkInterrupted
    case sharedDisplayChanged
    case hostBusy
    case hostPermissionsMissing
    case hostAccessibilityMissing
    case hostScreenRecordingMissing
}

public struct Device: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case host
        case controller
    }

    public let role: Role
    public let name: String
    public let installationID: String
    public let online: Bool

    public init(role: Role, name: String, installationID: String, online: Bool) {
        self.role = role
        self.name = name
        self.installationID = installationID
        self.online = online
    }

    private enum CodingKeys: String, CodingKey {
        case role, name, online
        case installationID = "installationId"
    }
}

public struct ICEServer: Codable, Equatable, Sendable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

public struct ICECandidate: Codable, Equatable, Sendable {
    public let candidate: String
    public let sdpMid: String?
    public let sdpMLineIndex: Int?

    public init(candidate: String, sdpMid: String? = nil, sdpMLineIndex: Int? = nil) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }
}

public struct SignalingMessage: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case registerHost
        case registerController
        case deviceList
        case sessionRequest
        case sessionStarted
        case sessionRejected
        case offer
        case answer
        case iceCandidate
        case sessionEnded
    }

    public enum Payload: Equatable, Sendable {
        case registerHost(name: String, installationID: String, accessKey: String? = nil)
        case registerController(name: String, installationID: String, accessKey: String? = nil)
        case deviceList([Device])
        case sessionRequest(hostInstallationID: String)
        case sessionStarted(sessionID: String, iceServers: [ICEServer], controllerName: String? = nil)
        case sessionRejected(reason: DisconnectReason)
        case offer(sessionID: String, sdp: String)
        case answer(sessionID: String, sdp: String)
        case iceCandidate(sessionID: String, candidate: ICECandidate)
        case sessionEnded(sessionID: String, reason: DisconnectReason)

        fileprivate var kind: Kind {
            switch self {
            case .registerHost: .registerHost
            case .registerController: .registerController
            case .deviceList: .deviceList
            case .sessionRequest: .sessionRequest
            case .sessionStarted: .sessionStarted
            case .sessionRejected: .sessionRejected
            case .offer: .offer
            case .answer: .answer
            case .iceCandidate: .iceCandidate
            case .sessionEnded: .sessionEnded
            }
        }
    }

    public let payload: Payload
    public let authorization: String?
    public var kind: Kind { payload.kind }

    public init(_ payload: Payload, authorization: String? = nil) {
        self.payload = payload
        self.authorization = authorization
    }

    package static func decodeJSON(_ data: Data) throws -> Self {
        // Foundation also accepts UTF-16 and UTF-32. The wire format uses UTF-8,
        // where a zero byte cannot occur in JSON text.
        guard !data.contains(0) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected UTF-8 signaling JSON"))
        }

        let decoder = JSONDecoder()
        let message = try decoder.decode(Self.self, from: data)
        try rejectDuplicateJSONKeys(in: data, using: decoder)
        return message
    }

    private static func rejectDuplicateJSONKeys(in data: Data, using decoder: JSONDecoder) throws {
        // The decoder has checked the syntax. Look at the original bytes because
        // its keyed containers have already collapsed duplicate keys.
        let bytes = Array(data)
        let quote = UInt8(ascii: "\"")
        let backslash = UInt8(ascii: "\\")
        let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var objectKeys: [Set<Data>] = []
        var index = 0

        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "{"):
                objectKeys.append([])
            case UInt8(ascii: "}"):
                objectKeys.removeLast()
            case quote:
                let start = index - 1
                while index < bytes.count {
                    let byte = bytes[index]
                    index += 1
                    if byte == quote { break }
                    if byte == backslash { index += 1 }
                }
                var next = index
                while next < bytes.count, whitespace.contains(bytes[next]) {
                    next += 1
                }
                if next < bytes.count, bytes[next] == UInt8(ascii: ":") {
                    let key = try decoder.decode(String.self, from: Data(bytes[start..<index]))
                    // Compare decoded UTF-8 bytes to avoid Swift String's canonical equivalence.
                    if !objectKeys[objectKeys.count - 1].insert(Data(key.utf8)).inserted {
                        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Duplicate JSON object key"))
                    }
                }
            default:
                break
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, authorization, name, devices, iceServers, reason, sdp, candidate
        case controllerName, accessKey
        case installationID = "installationId"
        case hostInstallationID = "hostInstallationId"
        case sessionID = "sessionId"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        authorization = try fields.decodeIfPresent(String.self, forKey: .authorization)
        switch try fields.decode(Kind.self, forKey: .type) {
        case .registerHost:
            payload = .registerHost(
                name: try fields.decode(String.self, forKey: .name),
                installationID: try fields.decode(String.self, forKey: .installationID),
                accessKey: try fields.decodeIfPresent(String.self, forKey: .accessKey)
            )
        case .registerController:
            payload = .registerController(
                name: try fields.decode(String.self, forKey: .name),
                installationID: try fields.decode(String.self, forKey: .installationID),
                accessKey: try fields.decodeIfPresent(String.self, forKey: .accessKey)
            )
        case .deviceList:
            payload = .deviceList(try fields.decode([Device].self, forKey: .devices))
        case .sessionRequest:
            payload = .sessionRequest(hostInstallationID: try fields.decode(String.self, forKey: .hostInstallationID))
        case .sessionStarted:
            payload = .sessionStarted(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                iceServers: try fields.decode([ICEServer].self, forKey: .iceServers),
                controllerName: try fields.decodeIfPresent(String.self, forKey: .controllerName)
            )
        case .sessionRejected:
            payload = .sessionRejected(reason: try fields.decode(DisconnectReason.self, forKey: .reason))
        case .offer:
            payload = .offer(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                sdp: try fields.decode(String.self, forKey: .sdp)
            )
        case .answer:
            payload = .answer(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                sdp: try fields.decode(String.self, forKey: .sdp)
            )
        case .iceCandidate:
            payload = .iceCandidate(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                candidate: try fields.decode(ICECandidate.self, forKey: .candidate)
            )
        case .sessionEnded:
            payload = .sessionEnded(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                reason: try fields.decode(DisconnectReason.self, forKey: .reason)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind, forKey: .type)
        try fields.encodeIfPresent(authorization, forKey: .authorization)
        switch payload {
        case let .registerHost(name, installationID, accessKey), let .registerController(name, installationID, accessKey):
            try fields.encode(name, forKey: .name)
            try fields.encode(installationID, forKey: .installationID)
            try fields.encodeIfPresent(accessKey, forKey: .accessKey)
        case let .deviceList(devices):
            try fields.encode(devices, forKey: .devices)
        case let .sessionRequest(hostInstallationID):
            try fields.encode(hostInstallationID, forKey: .hostInstallationID)
        case let .sessionStarted(sessionID, iceServers, controllerName):
            try fields.encodeIfPresent(controllerName, forKey: .controllerName)
            try fields.encode(sessionID, forKey: .sessionID)
            try fields.encode(iceServers, forKey: .iceServers)
        case let .sessionRejected(reason):
            try fields.encode(reason, forKey: .reason)
        case let .offer(sessionID, sdp), let .answer(sessionID, sdp):
            try fields.encode(sessionID, forKey: .sessionID)
            try fields.encode(sdp, forKey: .sdp)
        case let .iceCandidate(sessionID, candidate):
            try fields.encode(sessionID, forKey: .sessionID)
            try fields.encode(candidate, forKey: .candidate)
        case let .sessionEnded(sessionID, reason):
            try fields.encode(sessionID, forKey: .sessionID)
            try fields.encode(reason, forKey: .reason)
        }
    }
}
