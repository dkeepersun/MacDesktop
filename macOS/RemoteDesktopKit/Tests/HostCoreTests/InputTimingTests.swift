import CoreGraphics
import CoreVideo
import HostCore
import RemoteCore
import Testing

@Test(.timeLimit(.minutes(1))) @MainActor func hostReportsWhereEchoedInputSpentItsTime() async throws {
    var now = ContinuousClock.now
    let peer = TimingHostPeer { now += .milliseconds(1) }
    let capture = TimingCapture()
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: TimingHostAccess(),
        inject: { _ in
            now += .milliseconds(3)
            return true
        },
        now: { now }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "timing", iceServers: [])))
    peer.onInput?(.opened)

    for (id, action) in [(UInt64(1), InputMessage.Action.down(.left, 1, CGPoint(x: 0.5, y: 0.5))),
                         (2, .up(.left, 1, CGPoint(x: 0.5, y: 0.5)))] {
        var message = InputMessage(id, action)
        message.receivedAt = now
        // The main thread picks the message up 2 ms after WebRTC delivered it.
        now += .milliseconds(2)
        peer.onInput?(.message(message))
        try #require(await timingWait { peer.echoes.count == Int(id) })
    }
    #expect(peer.echoes == [InputMessage(1, .echo), InputMessage(2, .echo)])

    try #require(await timingWait(.seconds(8)) { peer.videoDiagnostics.last?.inputTiming != nil })
    let timing = try #require(peer.videoDiagnostics.last?.inputTiming)
    #expect(timing == HostInputTiming(echoes: 2, queueMilliseconds: 2, injectMilliseconds: 3,
                                      echoMilliseconds: 1, maximumMilliseconds: 6))
    #expect(host.sessionDiagnosticsText?.contains("主机输入回显：2 次，排队 2 ms，注入 3 ms，发送回显 1 ms，最长 6 ms") == true)
    await host.close()
}

@MainActor private final class TimingHostPeer: HostSessionPeer {
    var onPathChange: PeerPathHandler?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    let hasInputBufferCapacity = true
    let transferChannel: (any TransferChannel)? = nil
    private(set) var echoes: [InputMessage] = []
    private(set) var videoDiagnostics: [HostVideoDiagnostics] = []
    private let onSend: () -> Void

    init(onSend: @escaping () -> Void) { self.onSend = onSend }

    func sendInput(_ message: InputMessage) -> Bool {
        onSend()
        echoes.append(message)
        return true
    }
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool { true }
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool {
        videoDiagnostics.append(sample)
        return true
    }
    func sendCursor(_ shape: CursorShape) async -> Bool { true }
    func readStatistics() async -> PeerStatistics { PeerStatistics() }
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> { Task { nil } }
    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        TimingVideoSink()
    }
    func createDataChannel(label: String) throws {}
    func makeOffer() async throws -> String { "offer" }
    func makeAnswer() async throws -> String { "answer" }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {}
}

private final class TimingVideoSink: SharedDisplayVideoSink {
    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool { true }
}

@MainActor private final class TimingCapture: DisplayCapture {
    let frameCounts = CaptureFrameCounts()
    let mainDisplay: SharedDisplayConfiguration? = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    )
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    let displayBounds: CGRect? = CGRect(x: 0, y: 0, width: 800, height: 450)
    func checkScreenRecording() async throws {}
    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration, frameRatePaused: Bool,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {}
    func setFrameRatePaused(_ paused: Bool) {}
    func refreshStaticFrame() {}
    func stop() async {}
}

@MainActor private final class TimingHostAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    let accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func openSettings(_ url: URL) {}
    func resetAccessibility() async -> AccessibilityResetResult { .failed }
}

@MainActor private func timingWait(_ timeout: Duration = .seconds(3), until ready: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !ready() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}
