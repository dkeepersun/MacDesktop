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
        try validateJSONStringsAndKeys(in: data, using: decoder)
        return message
    }

    private struct JSONContainer {
        let closingByte: UInt8
        var keys: Set<Data> = []
    }

    private static func validateJSONStringsAndKeys(in data: Data, using decoder: JSONDecoder) throws {
        // Foundation collapses duplicate keys, allows trailing commas, and can
        // skip validating unused string values. Check the original tokens.
        let bytes = Array(data)
        let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        let objectEnd = UInt8(ascii: "}")
        let arrayEnd = UInt8(ascii: "]")
        var containers: [JSONContainer] = []
        var index = 0

        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "{"):
                containers.append(JSONContainer(closingByte: objectEnd))
            case UInt8(ascii: "["):
                containers.append(JSONContainer(closingByte: arrayEnd))
            case objectEnd, arrayEnd:
                guard containers.popLast()?.closingByte == byte else {
                    throw invalidJSON("Mismatched JSON container")
                }
            case UInt8(ascii: ","):
                while index < bytes.count, whitespace.contains(bytes[index]) {
                    index += 1
                }
                if index < bytes.count, bytes[index] == objectEnd || bytes[index] == arrayEnd {
                    throw invalidJSON("Trailing comma in JSON container")
                }
            case UInt8(ascii: "\""):
                let start = index - 1
                let hasUnicodeEscape = try scanJSONString(bytes, index: &index)
                var next = index
                while next < bytes.count, whitespace.contains(bytes[next]) {
                    next += 1
                }
                let isKey = next < bytes.count && bytes[next] == UInt8(ascii: ":")
                if isKey || hasUnicodeEscape {
                    // Decoding the whole token also checks Unicode surrogate pairing.
                    let string = try decoder.decode(String.self, from: Data(bytes[start..<index]))
                    guard isKey else { continue }
                    guard let object = containers.indices.last, containers[object].closingByte == objectEnd else {
                        throw invalidJSON("JSON object key outside an object")
                    }
                    // Compare decoded UTF-8 bytes to avoid Swift String's canonical equivalence.
                    if !containers[object].keys.insert(Data(string.utf8)).inserted {
                        throw invalidJSON("Duplicate JSON object key")
                    }
                }
            default:
                break
            }
        }
        guard containers.isEmpty else { throw invalidJSON("Unterminated JSON container") }
    }

    private static func scanJSONString(_ bytes: [UInt8], index: inout Int) throws -> Bool {
        var hasUnicodeEscape = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""):
                return hasUnicodeEscape
            case UInt8(ascii: "\\"):
                guard index < bytes.count else { throw invalidJSON("Incomplete JSON escape") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "u"):
                    guard bytes.count - index >= 4, bytes[index..<(index + 4)].allSatisfy({
                        (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0)
                    }) else {
                        throw invalidJSON("Invalid JSON Unicode escape")
                    }
                    index += 4
                    hasUnicodeEscape = true
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"),
                    UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                    break
                default:
                    throw invalidJSON("Invalid JSON escape")
                }
            case 0..<0x20:
                throw invalidJSON("Unescaped control byte in JSON string")
            default:
                break
            }
        }
        throw invalidJSON("Unterminated JSON string")
    }

    private static func invalidJSON(_ description: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: description))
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
