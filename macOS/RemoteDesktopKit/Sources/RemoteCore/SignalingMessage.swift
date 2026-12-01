import Foundation

public enum DisconnectReason: String, Codable, Sendable {
    case peerEnded
    case hostDisconnected
    case hostEndedSession
    case controllerDisconnected
    case networkInterrupted
    case networkPathChanged
    case sharedDisplayChanged
    case hostBusy
    case hostPermissionsMissing
    case hostAccessibilityMissing
    case hostScreenRecordingMissing
    /// Direct and relayed paths both failed before the input channel opened: the Go service issued no TURN
    /// server, or it did and no relayed path worked either (DKS-273). Both peers send these to a Go service
    /// that announces protocol 2 or later.
    case relayNotConfigured
    case relayUnreachable
    /// The controller derives these when its 60-second reconnect budget or its signaling ends a session, and
    /// never sends them: the Go service saw the host leave, the controller could not reach the Go service,
    /// or neither and the session still did not recover (DKS-273).
    case hostOffline
    case serverUnreachable
    case reconnectTimedOut
    /// A reason this build does not know, such as one a newer Go service or peer sends.
    case other

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    /// The session ended because the network failed. Session engines retry and recover these the same way
    /// as `networkInterrupted`; the detailed ones only tell the user what to check.
    public var isInterruption: Bool {
        switch self {
        case .networkInterrupted, .networkPathChanged, .relayNotConfigured, .relayUnreachable,
             .hostOffline, .serverUnreachable, .reconnectTimedOut: true
        default: false
        }
    }

    /// Why a session that never opened its input channel failed when ICE did.
    package static func iceFailed(iceServers: [ICEServer]) -> DisconnectReason {
        let issuesRelay = iceServers.contains { $0.urls.contains { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") } }
        return issuesRelay ? .relayUnreachable : .relayNotConfigured
    }

    /// The reason to send to the Go service. Go services before protocol 2 close the connection with 1008 for
    /// a reason they do not know, so they get `networkInterrupted`. `nil` is a Go service not heard from yet,
    /// such as while registering. Reasons only the controller derives never leave the App.
    package func reported(toServiceProtocol version: Int?) -> DisconnectReason {
        switch self {
        case .relayNotConfigured, .relayUnreachable:
            (version ?? 0) >= SignalingMessage.detailedReasonsProtocolVersion ? self : .networkInterrupted
        case .hostOffline, .serverUnreachable, .reconnectTimedOut: .networkInterrupted
        default: self
        }
    }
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
    /// What an online host reported (DKS-276). Empty for controllers, offline hosts and hosts that predate it.
    public let status: [HostStatus]
    /// The controller in a session with this host, while the host reports its state.
    public let inUseBy: DeviceReference?
    /// A host of another account that a share code grants this controller (DKS-508).
    public let shared: Bool

    public init(
        role: Role, name: String, installationID: String, online: Bool,
        status: [HostStatus] = [], inUseBy: DeviceReference? = nil, shared: Bool = false
    ) {
        self.role = role
        self.name = name
        self.installationID = installationID
        self.online = online
        self.status = status
        self.inUseBy = inUseBy
        self.shared = shared
    }

    private enum CodingKeys: String, CodingKey {
        case role, name, online, status, inUseBy, shared
        case installationID = "installationId"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        role = try fields.decode(Role.self, forKey: .role)
        name = try fields.decode(String.self, forKey: .name)
        installationID = try fields.decode(String.self, forKey: .installationID)
        online = try fields.decode(Bool.self, forKey: .online)
        // The host's state is a hint: a code this build does not know, or a malformed field, leaves it out.
        let codes = (try? fields.decodeIfPresent([String].self, forKey: .status)) ?? nil
        status = codes?.compactMap(HostStatus.init(rawValue:)) ?? []
        inUseBy = (try? fields.decodeIfPresent(DeviceReference.self, forKey: .inUseBy)) ?? nil
        shared = (try? fields.decodeIfPresent(Bool.self, forKey: .shared)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(role, forKey: .role)
        try fields.encode(name, forKey: .name)
        try fields.encode(installationID, forKey: .installationID)
        try fields.encode(online, forKey: .online)
        if !status.isEmpty { try fields.encode(status, forKey: .status) }
        try fields.encodeIfPresent(inUseBy, forKey: .inUseBy)
        if shared { try fields.encode(true, forKey: .shared) }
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

public struct SessionResume: Codable, Equatable, Sendable {
    public let sessionID: String?
    public let peerInstallationID: String?
    public let elapsedSeconds: Int64?
    public let endReason: DisconnectReason?

    // An empty object advertises support without claiming an existing session.
    public init() {
        sessionID = nil
        peerInstallationID = nil
        elapsedSeconds = nil
        endReason = nil
    }

    public init(sessionID: String, peerInstallationID: String, elapsedSeconds: Int64) {
        self.sessionID = sessionID
        self.peerInstallationID = peerInstallationID
        self.elapsedSeconds = elapsedSeconds
        endReason = nil
    }

    public init(sessionID: String, peerInstallationID: String, endReason: DisconnectReason) {
        self.sessionID = sessionID
        self.peerInstallationID = peerInstallationID
        elapsedSeconds = nil
        self.endReason = endReason
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case peerInstallationID = "peerInstallationId"
        case elapsedSeconds, endReason
    }
}

/// What a controller's statistics overlay shows about its session, reported to the Go service every 10 seconds for the
/// admin console (DKS-512). Every field but the session is optional; the candidate types come with a relayed path.
public struct SessionStats: Codable, Equatable, Sendable {
    public enum Path: String, Codable, Sendable {
        case direct, relay
    }

    public let sessionID: String
    public let path: Path?
    public let localCandidateType: ICECandidateType?
    public let remoteCandidateType: ICECandidateType?
    public let rttMs: Double?
    public let bitrateKbps: Double?
    public let fps: Double?
    public let packetLossPercent: Double?
    public let width: Int?
    public let height: Int?
    public let inputEchoMs: Double?

    public init(
        sessionID: String, path: Path? = nil, localCandidateType: ICECandidateType? = nil,
        remoteCandidateType: ICECandidateType? = nil, rttMs: Double? = nil, bitrateKbps: Double? = nil,
        fps: Double? = nil, packetLossPercent: Double? = nil, width: Int? = nil, height: Int? = nil,
        inputEchoMs: Double? = nil
    ) {
        self.sessionID = sessionID
        self.path = path
        self.localCandidateType = localCandidateType
        self.remoteCandidateType = remoteCandidateType
        self.rttMs = rttMs
        self.bitrateKbps = bitrateKbps
        self.fps = fps
        self.packetLossPercent = packetLossPercent
        self.width = width
        self.height = height
        self.inputEchoMs = inputEchoMs
    }

    private enum CodingKeys: String, CodingKey {
        case path, localCandidateType, remoteCandidateType, rttMs, bitrateKbps, fps, packetLossPercent, width, height
        case inputEchoMs
        case sessionID = "sessionId"
    }
}

public struct SignalingMessage: Codable, Equatable, Sendable {
    /// Registrations carry it. Unversioned registrations predate DKS-257 and count as protocol 0.
    /// Protocol 2 understands the relay reasons (DKS-273); the Go service turns them into
    /// `networkInterrupted` for devices that register with an older protocol.
    package static let currentProtocolVersion = 2
    package static let detailedReasonsProtocolVersion = 2
    package static let appVersion = appVersion(of: .main)

    /// Registrations carry it for the admin console (DKS-511), such as "Version 26.1 (Build 25B78)".
    package static let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

    package static func appVersion(of bundle: Bundle) -> String? {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// A well-formed message whose `type` this build does not know. The receive loop skips it.
    package struct UnknownType: Error {
        package let type: String
    }

    public enum Kind: String, Codable, CaseIterable, Sendable {
        case registerHost
        case registerController
        case registerControllerTest
        case deviceList
        case sessionRequest
        case sessionStarted
        case inputChannelReady
        case inputChannelProbe
        case sessionRejected
        case offer
        case answer
        case iceCandidate
        case sessionEnded
        case hostState
        case createShareCode
        case deleteShareCode
        case shareCode
        case shareCodeState
        case useShareCode
        case removeSharedHost
        case shareCodeAccepted
        case shareCodeRejected
        case shareCodeRevoked
        case sessionStats
        case hostThumbnail
        case hostThumbnails
    }

    public enum Payload: Equatable, Sendable {
        case registerHost(name: String, installationID: String)
        case registerController(name: String, installationID: String)
        case registerControllerTest(name: String, installationID: String)
        case deviceList([Device])
        case sessionRequest(hostInstallationID: String, reconnecting: Bool = false)
        case sessionStarted(
            sessionID: String, iceServers: [ICEServer], controllerName: String? = nil,
            controllerInstallationID: String? = nil, reconnecting: Bool = false, confirmInputChannel: Bool = false
        )
        case inputChannelReady(sessionID: String, open: Bool = true)
        case inputChannelProbe(sessionID: String)
        case sessionRejected(reason: DisconnectReason)
        case offer(sessionID: String, sdp: String)
        case answer(sessionID: String, sdp: String)
        case iceCandidate(sessionID: String, candidate: ICECandidate)
        case sessionEnded(sessionID: String, reason: DisconnectReason)
        /// The host's state, sent after it registers and whenever it changes (DKS-276).
        case hostState(status: [HostStatus])
        /// A host asks the Go service to replace its share code (DKS-488).
        case createShareCode
        /// A host deletes its share code as it signs out.
        case deleteShareCode
        /// The Go service's answer, to that host only: the new code and its ID.
        case shareCode(code: String, codeID: String)
        /// Sent to a host after it registers: the ID of its current share code, `nil` when it has none. `failed`
        /// answers a `createShareCode` that did not work; the code with `codeID` stays.
        case shareCodeState(codeID: String?, failed: Bool = false)
        /// A signed-in controller adds the host of a share code, of another account (DKS-508).
        case useShareCode(code: String)
        /// The controller gives up a shared host.
        case removeSharedHost(hostInstallationID: String)
        /// The Go service's answers to `useShareCode`: the host the code grants, or the prompt to show.
        case shareCodeAccepted(code: String, hostInstallationID: String)
        /// `temporary` marks a refusal the code itself is not the cause of (too many wrong codes, too many controllers on
        /// the host): the controller keeps the code then (DKS-520).
        case shareCodeRejected(code: String, reason: String, temporary: Bool = false)
        /// The controller lost a shared host: its code was replaced, or the host is gone. `reason` is the prompt.
        case shareCodeRevoked(hostInstallationID: String, reason: String)
        /// The controller's report of how its session goes, every 10 seconds while it runs (DKS-512).
        case sessionStats(SessionStats)
        /// The host's picture of its main display, or word that it shows none, for the host cards (DKS-515), with
        /// whether share code users may see it.
        case hostThumbnail(HostThumbnailReport)
        /// The Go service passes thumbnails on to the controllers that see the hosts, one or several at a time.
        case hostThumbnails([HostThumbnailNotice])

        fileprivate var isRegistration: Bool {
            switch self {
            case .registerHost, .registerController, .registerControllerTest: true
            default: false
            }
        }

        fileprivate var kind: Kind {
            switch self {
            case .registerHost: .registerHost
            case .registerController: .registerController
            case .registerControllerTest: .registerControllerTest
            case .deviceList: .deviceList
            case .sessionRequest: .sessionRequest
            case .sessionStarted: .sessionStarted
            case .inputChannelReady: .inputChannelReady
            case .inputChannelProbe: .inputChannelProbe
            case .sessionRejected: .sessionRejected
            case .offer: .offer
            case .answer: .answer
            case .iceCandidate: .iceCandidate
            case .sessionEnded: .sessionEnded
            case .hostState: .hostState
            case .createShareCode: .createShareCode
            case .deleteShareCode: .deleteShareCode
            case .shareCode: .shareCode
            case .shareCodeState: .shareCodeState
            case .useShareCode: .useShareCode
            case .removeSharedHost: .removeSharedHost
            case .shareCodeAccepted: .shareCodeAccepted
            case .shareCodeRejected: .shareCodeRejected
            case .shareCodeRevoked: .shareCodeRevoked
            case .sessionStats: .sessionStats
            case .hostThumbnail: .hostThumbnail
            case .hostThumbnails: .hostThumbnails
            }
        }
    }

    public let payload: Payload
    public let authorization: String?
    public let sessionResume: SessionResume?
    /// The device credential an account sign-in issued, sent with a registration (D-10).
    public let deviceCredential: String?
    /// A host says it offers share codes, so the Go service tells it which code is current after it registers.
    public let supportsShareCodes: Bool
    public let protocolVersion: Int?
    public let appVersion: String?
    public let osVersion: String?
    public var kind: Kind { payload.kind }

    public init(
        _ payload: Payload, authorization: String? = nil, sessionResume: SessionResume? = nil,
        deviceCredential: String? = nil, supportsShareCodes: Bool = false
    ) {
        self.payload = payload
        self.authorization = authorization
        self.sessionResume = sessionResume
        self.deviceCredential = payload.isRegistration ? deviceCredential : nil
        self.supportsShareCodes = payload.isRegistration && supportsShareCodes
        protocolVersion = payload.isRegistration ? Self.currentProtocolVersion : nil
        appVersion = payload.isRegistration ? Self.appVersion : nil
        osVersion = payload.isRegistration ? Self.osVersion : nil
    }

    private enum CodingKeys: String, CodingKey {
        case type, authorization, name, devices, iceServers, reason, sdp, candidate
        case controllerName, reconnecting, sessionResume, confirmInputChannel, open
        case protocolVersion, appVersion, osVersion, deviceCredential, status, code, failed, temporary, supportsShareCodes
        case thumbnails
        case codeID = "codeId"
        case installationID = "installationId"
        case hostInstallationID = "hostInstallationId"
        case controllerInstallationID = "controllerInstallationId"
        case sessionID = "sessionId"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        authorization = try fields.decodeIfPresent(String.self, forKey: .authorization)
        sessionResume = try fields.decodeIfPresent(SessionResume.self, forKey: .sessionResume)
        deviceCredential = try fields.decodeIfPresent(String.self, forKey: .deviceCredential)
        supportsShareCodes = try fields.decodeIfPresent(Bool.self, forKey: .supportsShareCodes) ?? false
        protocolVersion = try fields.decodeIfPresent(Int.self, forKey: .protocolVersion)
        appVersion = try fields.decodeIfPresent(String.self, forKey: .appVersion)
        osVersion = try fields.decodeIfPresent(String.self, forKey: .osVersion)
        let type = try fields.decode(String.self, forKey: .type)
        guard let kind = Kind(rawValue: type) else { throw UnknownType(type: type) }
        switch kind {
        case .registerHost:
            payload = .registerHost(
                name: try fields.decode(String.self, forKey: .name),
                installationID: try fields.decode(String.self, forKey: .installationID)
            )
        case .registerController:
            payload = .registerController(
                name: try fields.decode(String.self, forKey: .name),
                installationID: try fields.decode(String.self, forKey: .installationID)
            )
        case .registerControllerTest:
            payload = .registerControllerTest(
                name: try fields.decode(String.self, forKey: .name),
                installationID: try fields.decode(String.self, forKey: .installationID)
            )
        case .deviceList:
            payload = .deviceList(try fields.decode([Device].self, forKey: .devices))
        case .sessionRequest:
            payload = .sessionRequest(
                hostInstallationID: try fields.decode(String.self, forKey: .hostInstallationID),
                reconnecting: try fields.decodeIfPresent(Bool.self, forKey: .reconnecting) ?? false
            )
        case .sessionStarted:
            payload = .sessionStarted(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                iceServers: try fields.decode([ICEServer].self, forKey: .iceServers),
                controllerName: try fields.decodeIfPresent(String.self, forKey: .controllerName),
                controllerInstallationID: try fields.decodeIfPresent(String.self, forKey: .controllerInstallationID),
                reconnecting: try fields.decodeIfPresent(Bool.self, forKey: .reconnecting) ?? false,
                confirmInputChannel: try fields.decodeIfPresent(Bool.self, forKey: .confirmInputChannel) ?? false
            )
        case .inputChannelReady:
            payload = .inputChannelReady(
                sessionID: try fields.decode(String.self, forKey: .sessionID),
                open: try fields.decodeIfPresent(Bool.self, forKey: .open) ?? true
            )
        case .inputChannelProbe:
            payload = .inputChannelProbe(sessionID: try fields.decode(String.self, forKey: .sessionID))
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
        case .hostState:
            payload = .hostState(status: try fields.decode([String].self, forKey: .status)
                .compactMap(HostStatus.init(rawValue:)))
        case .createShareCode:
            payload = .createShareCode
        case .deleteShareCode:
            payload = .deleteShareCode
        case .shareCode:
            payload = .shareCode(code: try fields.decode(String.self, forKey: .code),
                                 codeID: try fields.decode(String.self, forKey: .codeID))
        case .shareCodeState:
            payload = .shareCodeState(codeID: try fields.decodeIfPresent(String.self, forKey: .codeID),
                                      failed: try fields.decodeIfPresent(Bool.self, forKey: .failed) ?? false)
        case .useShareCode:
            payload = .useShareCode(code: try fields.decode(String.self, forKey: .code))
        case .removeSharedHost:
            payload = .removeSharedHost(hostInstallationID: try fields.decode(String.self, forKey: .hostInstallationID))
        case .shareCodeAccepted:
            payload = .shareCodeAccepted(code: try fields.decode(String.self, forKey: .code),
                                         hostInstallationID: try fields.decode(String.self, forKey: .hostInstallationID))
        case .shareCodeRejected:
            payload = .shareCodeRejected(code: try fields.decode(String.self, forKey: .code),
                                         reason: try fields.decode(String.self, forKey: .reason),
                                         temporary: try fields.decodeIfPresent(Bool.self, forKey: .temporary) ?? false)
        case .shareCodeRevoked:
            payload = .shareCodeRevoked(hostInstallationID: try fields.decode(String.self, forKey: .hostInstallationID),
                                        reason: try fields.decode(String.self, forKey: .reason))
        case .sessionStats:
            payload = .sessionStats(try SessionStats(from: decoder))
        case .hostThumbnail:
            payload = .hostThumbnail(try HostThumbnailReport(from: decoder))
        case .hostThumbnails:
            payload = .hostThumbnails(try fields.decode(LenientThumbnailNotices.self, forKey: .thumbnails).notices)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind, forKey: .type)
        try fields.encodeIfPresent(authorization, forKey: .authorization)
        try fields.encodeIfPresent(sessionResume, forKey: .sessionResume)
        try fields.encodeIfPresent(protocolVersion, forKey: .protocolVersion)
        try fields.encodeIfPresent(appVersion, forKey: .appVersion)
        try fields.encodeIfPresent(osVersion, forKey: .osVersion)
        switch payload {
        case let .registerHost(name, installationID),
             let .registerController(name, installationID),
             let .registerControllerTest(name, installationID):
            try fields.encode(name, forKey: .name)
            try fields.encode(installationID, forKey: .installationID)
            try fields.encodeIfPresent(deviceCredential, forKey: .deviceCredential)
            if supportsShareCodes { try fields.encode(true, forKey: .supportsShareCodes) }
        case let .deviceList(devices):
            try fields.encode(devices, forKey: .devices)
        case let .sessionRequest(hostInstallationID, reconnecting):
            try fields.encode(hostInstallationID, forKey: .hostInstallationID)
            if reconnecting { try fields.encode(true, forKey: .reconnecting) }
        case let .sessionStarted(sessionID, iceServers, controllerName, controllerInstallationID, reconnecting,
                                 confirmInputChannel):
            try fields.encodeIfPresent(controllerName, forKey: .controllerName)
            try fields.encodeIfPresent(controllerInstallationID, forKey: .controllerInstallationID)
            try fields.encode(sessionID, forKey: .sessionID)
            try fields.encode(iceServers, forKey: .iceServers)
            if reconnecting { try fields.encode(true, forKey: .reconnecting) }
            if confirmInputChannel { try fields.encode(true, forKey: .confirmInputChannel) }
        case let .inputChannelReady(sessionID, open):
            try fields.encode(sessionID, forKey: .sessionID)
            if !open { try fields.encode(false, forKey: .open) }
        case let .inputChannelProbe(sessionID):
            try fields.encode(sessionID, forKey: .sessionID)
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
        case let .hostState(status):
            try fields.encode(status, forKey: .status)
        case .createShareCode, .deleteShareCode:
            break
        case let .shareCode(code, codeID):
            try fields.encode(code, forKey: .code)
            try fields.encode(codeID, forKey: .codeID)
        case let .shareCodeState(codeID, failed):
            try fields.encodeIfPresent(codeID, forKey: .codeID)
            if failed { try fields.encode(true, forKey: .failed) }
        case let .useShareCode(code):
            try fields.encode(code, forKey: .code)
        case let .removeSharedHost(hostInstallationID):
            try fields.encode(hostInstallationID, forKey: .hostInstallationID)
        case let .shareCodeAccepted(code, hostInstallationID):
            try fields.encode(code, forKey: .code)
            try fields.encode(hostInstallationID, forKey: .hostInstallationID)
        case let .shareCodeRejected(code, reason, temporary):
            try fields.encode(code, forKey: .code)
            try fields.encode(reason, forKey: .reason)
            if temporary { try fields.encode(true, forKey: .temporary) }
        case let .shareCodeRevoked(hostInstallationID, reason):
            try fields.encode(hostInstallationID, forKey: .hostInstallationID)
            try fields.encode(reason, forKey: .reason)
        case let .sessionStats(stats):
            try stats.encode(to: encoder)
        case let .hostThumbnail(report):
            try report.encode(to: encoder)
        case let .hostThumbnails(notices):
            try fields.encode(notices, forKey: .thumbnails)
        }
    }
}
