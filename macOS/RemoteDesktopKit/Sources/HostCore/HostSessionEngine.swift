import ApplicationServices
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

public struct HostPermissions: Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool

    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }

    public static func current() -> Self {
        Self(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
    }

    fileprivate var missingPermissionReason: DisconnectReason? {
        switch (screenRecording, accessibility) {
        case (false, false): .hostPermissionsMissing
        case (false, true): .hostScreenRecordingMissing
        case (true, false): .hostAccessibilityMissing
        case (true, true): nil
        }
    }
}

@MainActor public final class HostSessionEngine {
    public var permissions: HostPermissions { readPermissions() }
    private let readPermissions: () -> HostPermissions
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?

    public init(
        capture: any DisplayCapture, readPermissions: @escaping () -> HostPermissions = HostPermissions.current,
        makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage
    ) {
        self.readPermissions = readPermissions
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil:
            if let reason = permissions.missingPermissionReason {
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
                return
            }
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            try await capture.start(sendingTo: sink)
            let offer = try await peer.makeOffer()
            try await session.announce(offer, type: .offer, send: send)
        case let .answer(id, sdp) where session?.id == id:
            try await session?.setRemoteDescription(sdp, type: .answer)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id:
            await close()
        default:
            break
        }
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func close() async {
        guard let session else { return }
        await capture.stop()
        session.close()
        self.session = nil
    }
}
