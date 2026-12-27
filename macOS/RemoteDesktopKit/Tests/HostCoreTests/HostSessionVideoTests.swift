import CoreGraphics
import CoreVideo
import Foundation
import HostCore
import RemoteCore
import Testing

@MainActor private final class PictureRequestPeer: HostSessionPeer {
    var onPathChange: PeerPathHandler?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    let hasInputBufferCapacity = true
    let transferChannel: (any TransferChannel)? = nil
    private(set) var videoConfiguration: SharedDisplayVideoConfiguration?
    private(set) var applied: [SessionVideoRequest] = []
    private(set) var offers = 0
    private(set) var tracks = 0
    private(set) var closed = false

    func sendInput(_ message: InputMessage) -> Bool { true }
    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        tracks += 1
        videoConfiguration = configuration
        return DiscardingSink()
    }
    func applySessionVideo(_ request: SessionVideoRequest) { applied.append(request) }
    func createDataChannel(label: String) throws {}
    func makeOffer() async throws -> String {
        offers += 1
        return "offer"
    }
    func sendCursor(_ shape: CursorShape) async -> Bool { true }
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool { true }
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool { true }
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> {
        close()
        return Task { nil }
    }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func makeAnswer() async throws -> String { "" }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func readStatistics() async -> PeerStatistics { PeerStatistics() }
    func close() { closed = true }
}

private final class DiscardingSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions) -> Bool {
        true
    }
}

@MainActor private final class PictureRequestCapture: DisplayCapture {
    enum VideoChange: Equatable {
        case frameRatePaused(Bool)
        case refresh
    }

    let displayBounds: CGRect? = CGRect(x: 0, y: 0, width: 800, height: 450)
    let mainDisplay: SharedDisplayConfiguration? = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    )
    let frameCounts = CaptureFrameCounts()
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    private(set) var starts = 0
    private(set) var videoChanges: [VideoChange] = []

    func checkScreenRecording() async throws {}
    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration, frameRatePaused: Bool,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws { starts += 1 }
    func stop() async {}
    func setFrameRatePaused(_ paused: Bool) { videoChanges.append(.frameRatePaused(paused)) }
    func refreshStaticFrame() { videoChanges.append(.refresh) }
}

@MainActor private struct PictureRequestAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    let accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@Test @MainActor func hostAppliesTheControllersPictureRequestWithoutRestartingTheSession() async throws {
    let peer = PictureRequestPeer()
    let capture = PictureRequestCapture()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: PictureRequestAccess(), makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session", iceServers: [])))
    // A controller that never sends the request keeps the host's own default.
    #expect(peer.videoConfiguration?.degradationPreference == .maintainResolution)
    peer.onInput?(.opened)

    let requests = [
        SessionVideoRequest(priority: .smoothness, paused: false),
        SessionVideoRequest(priority: .smoothness, paused: true),
        SessionVideoRequest(priority: .quality, paused: true),
        SessionVideoRequest(priority: .quality, paused: false),
        SessionVideoRequest(priority: .quality, paused: false),
    ]
    for request in requests { peer.onInput?(.sessionVideo(request)) }

    #expect(peer.applied == requests)
    #expect(peer.tracks == 1)
    #expect(peer.offers == 1)
    #expect(capture.videoChanges == [.frameRatePaused(true), .frameRatePaused(false), .refresh])
    #expect(capture.starts == 1)
    #expect(!peer.closed)
    #expect(host.state.active)
    #expect(sent.filter { $0.kind == .offer }.count == 1)
    await host.close()
}

@Test func picturePrioritiesMapToTheirDegradationPreferences() {
    #expect(SharedDisplayVideoConfiguration.DegradationPreference(.quality) == .maintainResolution)
    #expect(SharedDisplayVideoConfiguration.DegradationPreference(.smoothness) == .maintainFramerate)
}
