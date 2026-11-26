import CoreVideo
import Foundation
import HostCore
import RemoteCore
import ScreenCaptureKit
import Testing

@Test func hostRegistrationUsesHostRole() {
    let message = HostSignaling.registration(name: "Mac mini", installationID: "host-1")
    #expect(message.payload == .registerHost(name: "Mac mini", installationID: "host-1"))
}

@Test @MainActor func hostStartsSharingDisplayAndSendsOffer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var configuredServers: [ICEServer]?
    var configuredCodec: VideoCodec?
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { servers, codec in
        configuredServers = servers
        configuredCodec = codec
        return peer
    }, send: { sent.append($0) })

    let servers = [ICEServer(urls: ["stun:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: servers)))

    #expect(configuredServers == servers)
    #expect(configuredCodec == .h264)
    #expect(capture.sink === peer.video)
    #expect(peer.channelLabels == ["input"])
    #expect(sent == [SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer"))])
}

@Test @MainActor func hostQueuesEarlyICEUntilAnswerAndIgnoresOtherSessions() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    let candidate = ICECandidate(candidate: "valid-candidate", sdpMid: "0", sdpMLineIndex: 0)
    let other = ICECandidate(candidate: "other-candidate", sdpMid: "0", sdpMLineIndex: 0)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "old-session", candidate: other)))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    try await host.receive(SignalingMessage(.answer(sessionID: "old-session", sdp: "old-answer")))
    #expect(peer.steps.isEmpty)

    try await host.receive(SignalingMessage(.answer(sessionID: "session-1", sdp: "remote-answer")))
    #expect(peer.steps == ["remote-answer", "valid-candidate"])
}

@Test @MainActor func hostStopsCaptureAndClosesPeerWhenSessionEnds() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    #expect(capture.sink == nil)
    #expect(peer.closed)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsOfferBeforeBufferedLocalCandidate() async throws {
    let candidate = ICECandidate(candidate: "local", sdpMid: "0", sdpMLineIndex: 0)
    let peer = OfferPeer(localCandidates: AsyncStream { output in
        output.yield(candidate)
        output.finish()
    })
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { message in
        messages.continuation.yield(message)
    })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer")))
    #expect(await sent.next() == SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    await host.close()
}

@MainActor private final class OfferPeer: SessionPeer {
    let video = VideoSink()
    var channelLabels: [String] = []
    var steps: [String] = []
    let localCandidates: AsyncStream<ICECandidate>

    init(localCandidates: AsyncStream<ICECandidate> = AsyncStream { $0.finish() }) {
        self.localCandidates = localCandidates
    }

    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink {
        return video
    }

    func createDataChannel(label: String) throws {
        channelLabels.append(label)
    }

    func makeOffer() async throws -> String {
        return "local-offer"
    }

    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .answer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String { throw UnexpectedCall.makeAnswer }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws { steps.append(candidate.candidate) }
    private(set) var closed = false
    func close() { closed = true }

    private enum UnexpectedCall: Error {
        case makeAnswer
    }
}

private final class VideoSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {}
}

@MainActor private final class Capture: DisplayCapture {
    var startError: Error?
    var sink: (any SharedDisplayVideoSink)?

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        if let startError { throw startError }
        self.sink = sink
    }

    func stop() async {
        sink = nil
    }
}

@Test @MainActor func hostReportsCurrentPermissionsAndRejectsBeforeCapture() async throws {
    let cases: [(Bool, Bool, DisconnectReason?)] = [
        (false, false, .hostPermissionsMissing), (true, false, .hostAccessibilityMissing),
        (false, true, .hostScreenRecordingMissing), (true, true, nil),
    ]
    for (screen, accessibility, reason) in cases {
        let capture = Capture()
        var sent: [SignalingMessage] = []
        let access = HostPermissionAccess(screenGranted: { screen }, accessibilityGranted: { accessibility })
        let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                     send: { sent.append($0) })
        #expect(host.permissions.screenRecording == (screen ? .available : .missing))
        #expect(host.permissions.accessibility == accessibility)
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session", iceServers: [])))
        if let reason {
            #expect(sent.last?.payload == .sessionEnded(sessionID: "session", reason: reason))
            #expect(capture.sink == nil)
        } else {
            #expect(sent.last?.payload == .offer(sessionID: "session", sdp: "local-offer"))
        }
    }
}

@MainActor private func grantedHostPermissions() -> HostPermissionAccess {
    HostPermissionAccess(screenGranted: { true }, accessibilityGranted: { true })
}

@Test @MainActor func hostGuidesOwnerToRequestEachMissingPermission() {
    var requested: PrivacySettings?
    var destinations: [URL] = []
    let access = HostPermissionAccess(screenGranted: { false }, accessibilityGranted: { false },
                                      requestAuthorization: { requested = $0 }, openSettings: { url in
        #expect(requested?.url == url)
        destinations.append(url)
    })
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    #expect(host.permissions.requiresGuidance)
    access.request(.screenRecording)
    access.request(.accessibility)
    #expect(destinations == [PrivacySettings.screenRecording.url, PrivacySettings.accessibility.url])
    #expect(access.requestedScreenRecording)
}

@Test @MainActor func newlyGrantedScreenRecordingNeedsRestartBeforeSession() async throws {
    var granted = false
    let access = HostPermissionAccess(screenGranted: { granted }, accessibilityGranted: { true },
                                      checkCaptureAccess: { throw SCStreamError(.userDeclined) })
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    granted = true
    await access.checkNewScreenGrant()
    #expect(host.permissions.screenRecording == .needsRestart)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "pending", iceServers: [])))
    #expect(sent.last?.payload == .sessionEnded(sessionID: "pending", reason: .hostScreenRecordingMissing))
}

@Test @MainActor func capturePermissionDenialEndsOnlyTheSession() async throws {
    let capture = Capture()
    capture.startError = SCStreamError(.userDeclined)
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    for id in ["first", "second"] {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: id, iceServers: [])))
        #expect(sent.last?.payload == .sessionEnded(sessionID: id, reason: .hostScreenRecordingMissing))
    }
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(peer.closed)
}

@Test @MainActor func usableNewScreenGrantCanStartSessionWithoutRestart() async throws {
    var granted = false
    let access = HostPermissionAccess(screenGranted: { granted }, accessibilityGranted: { true },
                                      checkCaptureAccess: {})
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    granted = true
    await access.checkNewScreenGrant()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "ready", iceServers: [])))
    #expect(sent.last?.payload == .offer(sessionID: "ready", sdp: "local-offer"))
}
