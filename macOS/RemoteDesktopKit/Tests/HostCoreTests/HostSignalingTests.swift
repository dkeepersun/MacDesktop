import CoreVideo
import Foundation
import HostCore
import RemoteCore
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
    var check: @MainActor () async throws -> Void = {}
    var begin: @MainActor () async throws -> Void = {}
    var startError: Error?
    var sink: (any SharedDisplayVideoSink)?

    func checkScreenRecording() async throws { try await check() }

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        if let startError { throw startError }
        try await begin()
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
        let access = PermissionAccess(screenRecording: screen, accessibility: accessibility)
        let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                     send: { sent.append($0) })
        await host.refreshPermissions()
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

@MainActor private func grantedHostPermissions() -> PermissionAccess {
    PermissionAccess(screenRecording: true, accessibility: true)
}

@MainActor private final class PermissionAccess: HostPermissionAccess {
    var screenRecordingGranted: Bool
    var accessibilityGranted: Bool
    var onRequest: (PrivacySettings) -> Void = { _ in }
    private(set) var requested: [PrivacySettings] = []
    private(set) var destinations: [String] = []

    init(screenRecording: Bool, accessibility: Bool) {
        screenRecordingGranted = screenRecording
        accessibilityGranted = accessibility
    }

    func requestAuthorization(_ permission: PrivacySettings) {
        requested.append(permission)
        onRequest(permission)
    }

    func openSettings(_ url: URL) {
        destinations.append(url.absoluteString)
    }
}

@Test @MainActor func hostChecksNewScreenGrantWithoutAnOpenView() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = { throw DisplayCaptureError.screenRecordingDenied }
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    #expect(host.permissions.screenRecording == .missing)

    access.screenRecordingGranted = true
    let deadline = ContinuousClock.now + .seconds(5)
    while host.permissions.screenRecording != .needsRestart && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(host.permissions.requiresGuidance)
}

@Test @MainActor func hostRequestsMissingPermissionsAndRefreshesAfterRequest() {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    access.onRequest = { [weak access] permission in
        if permission == .accessibility { access?.accessibilityGranted = true }
    }
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    #expect(host.permissions.requiresGuidance)

    host.requestPermission(.screenRecording)
    host.requestPermission(.accessibility)

    #expect(access.requested == [.screenRecording, .accessibility])
    #expect(host.permissions.accessibility)
    #expect(host.requestedScreenRecording)
}

@Test @MainActor func hostOpensTheRequestedPrivacySettingsPage() {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })

    host.requestPermission(.screenRecording)
    host.requestPermission(.accessibility)

    #expect(access.destinations == [
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
    ])
}

@Test @MainActor func newlyGrantedScreenRecordingNeedsRestartBeforeSession() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = { throw DisplayCaptureError.screenRecordingDenied }
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    access.screenRecordingGranted = true
    await host.refreshPermissions()
    #expect(host.permissions.screenRecording == .needsRestart)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "pending", iceServers: [])))
    #expect(sent.last?.payload == .sessionEnded(sessionID: "pending", reason: .hostScreenRecordingMissing))
}

@Test @MainActor func capturePermissionDenialEndsOnlyTheSession() async throws {
    let capture = Capture()
    capture.startError = DisplayCaptureError.screenRecordingDenied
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
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    access.screenRecordingGranted = true
    await host.refreshPermissions()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "ready", iceServers: [])))
    #expect(sent.last?.payload == .offer(sessionID: "ready", sdp: "local-offer"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func newScreenGrantStaysUnavailableUntilCaptureIsVerified() async throws {
    let checks = SuspendedScreenChecks()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = checks.start
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    var started = checks.started.stream.makeAsyncIterator()
    defer { checks.finishPending() }

    access.onRequest = { [weak access] permission in
        if permission == .screenRecording { access?.screenRecordingGranted = true }
    }
    host.requestPermission(.screenRecording)
    #expect(host.permissions.screenRecording == .checking)
    let check = try #require(await started.next())
    #expect(host.permissions.screenRecording == .checking)

    checks.finish(check)
    await host.refreshPermissions()
    #expect(host.permissions.screenRecording == .available)
}

@Test @MainActor func pendingScreenCheckDoesNotReportAMissingScreenGrant() async throws {
    let access = PermissionAccess(screenRecording: true, accessibility: false)
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    try #require(host.permissions.screenRecording == .checking)

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "missing-ax", iceServers: [])))

    #expect(sent.last?.payload == .sessionEnded(sessionID: "missing-ax", reason: .hostAccessibilityMissing))
}

@Test @MainActor func successfulSessionCaptureCanVerifyAGrantAfterATransientCheckFailure() async throws {
    let capture = Capture()
    capture.check = { throw ProbeFailure.transient }
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "retry-capture", iceServers: [])))

    #expect(sent.last?.payload == .offer(sessionID: "retry-capture", sdp: "local-offer"))
    #expect(host.permissions.screenRecording == .available)
}

private enum ProbeFailure: Error {
    case transient
}

@Test(.timeLimit(.minutes(1))) @MainActor func refreshDuringSessionCaptureDoesNotOverrideItsVerification() async throws {
    let starting = SuspendedScreenChecks()
    let capture = Capture()
    var startingCapture = false
    capture.check = {
        if startingCapture { throw DisplayCaptureError.screenRecordingDenied }
        throw ProbeFailure.transient
    }
    capture.begin = {
        startingCapture = true
        try await starting.start()
    }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in OfferPeer() }, send: { _ in })
    var starts = starting.started.stream.makeAsyncIterator()
    defer { starting.finishPending() }

    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "starting", iceServers: [])))
    }
    let start = try #require(await starts.next())
    await host.refreshPermissions()
    starting.finish(start)
    try await request.value

    #expect(host.permissions.screenRecording == .available)
}

@Test(.timeLimit(.minutes(1))) @MainActor func staleScreenDenialCannotUndoAVerifiedGrant() async throws {
    let checks = SuspendedScreenChecks()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = checks.start
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    var started = checks.started.stream.makeAsyncIterator()
    defer { checks.finishPending() }

    access.screenRecordingGranted = true
    let oldRefresh = Task { await host.refreshPermissions() }
    let oldCheck = try #require(await started.next())
    access.screenRecordingGranted = false
    await host.refreshPermissions()
    #expect(host.permissions.screenRecording == .missing)

    access.screenRecordingGranted = true
    let newRefresh = Task { await host.refreshPermissions() }
    let newCheck = try #require(await started.next())
    checks.finish(newCheck)
    await newRefresh.value
    #expect(host.permissions.screenRecording == .available)

    checks.finish(oldCheck, error: DisplayCaptureError.screenRecordingDenied)
    await oldRefresh.value
    #expect(host.permissions.screenRecording == .available)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "regranted", iceServers: [])))
    #expect(sent.last?.payload == .offer(sessionID: "regranted", sdp: "local-offer"))
}

@MainActor private final class SuspendedScreenChecks {
    let started = AsyncStream.makeStream(of: Int.self)
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Void, any Error>] = [:]

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let id = nextID
            nextID += 1
            pending[id] = continuation
            started.continuation.yield(id)
        }
    }

    func finish(_ id: Int, error: (any Error)? = nil) {
        let continuation = pending.removeValue(forKey: id)
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    func finishPending() {
        for id in Array(pending.keys) { finish(id, error: CancellationError()) }
    }
}
