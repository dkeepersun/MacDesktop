import AppKit
@testable import ControllerCore
import CoreVideo
import Foundation
import HostCore
import Network
import RemoteCore
import Testing
@preconcurrency import WebRTC

/// The loopback tests run a real in-process WebRTC session and measure time on the main actor, which the host
/// and controller engines share here. These tests run one at a time, in a test target of their own, so no other
/// test holds the main actor while they measure (DKS-486). On two Macs each engine has its own main thread.
@Suite(.serialized) @MainActor struct InputLatencyTests {
    @Test(.timeLimit(.minutes(1))) func webRTCLoopbackEchoesTwoHundredClicksQuickly() async throws {
        // In-process WebRTC echoes in about 1 ms; the limits are the targets for two Macs on Wi-Fi.
        // A loaded test machine can hold up the main actor past the limit in any one session,
        // while a slow path in the input code would fail every session.
        var sessions: [EchoRoundTrips] = []
        // Building the image keeps the main thread busy for tens of milliseconds in a debug build. Right before
        // the first click, that made a loaded Mac hold back the main thread and the first click (DKS-582).
        let shape = CursorShape(hash: "arrow", hotSpotX: 4, hotSpotY: 4, image: try latencyCursorImage())
        while sessions.count < 3 {
            let session = try await echoTwoHundredClicks(sendingCursor: shape)
            sessions.append(session)
            if session.meetsTargets { break }
        }
        #expect(sessions.last?.meetsTargets == true, "\(sessions)")
    }

    private func echoTwoHundredClicks(sendingCursor shape: CursorShape) async throws -> EchoRoundTrips {
        let loopback = try await LatencyLoopback()
        defer { loopback.close() }
        loopback.controller.setPointerOverVideo(true)
        // The host sends a new cursor shape the size of the uncompressed system arrow while the clicks arrive.
        let sample = try #require(loopback.capture.sample)
        let cursor = Task { await sample(shape) }
        defer { cursor.cancel() }
        let picture = CGRect(x: 0, y: 0, width: 640, height: 480)
        for index in 0..<200 {
            let point = CGPoint(x: 20 + index, y: 240)
            loopback.controller.mouse(.down(.left, 1), at: point, in: picture)
            loopback.controller.mouse(.up(.left, 1), at: point, in: picture)
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(try await latencyWait(.seconds(10)) { loopback.posted.count == 400 })
        var expected: [PostedMouseEvent] = []
        for index in 0..<200 {
            // The 640 × 480 shared display matches the picture, so points map one to one.
            let point = CGPoint(x: 20 + index, y: 240)
            expected.append(PostedMouseEvent(kind: .down(.left), point: point, clickCount: 1))
            expected.append(PostedMouseEvent(kind: .up(.left), point: point, clickCount: 1))
        }
        #expect(loopback.posted == expected)
        // A lost echo, or one older than the 5-second window on a crawling Mac, fails the session's count.
        _ = try await latencyWait(.seconds(2)) { loopback.controller.inputEchoRoundTrips.count >= 400 }
        let roundTrips = EchoRoundTrips(loopback.controller.inputEchoRoundTrips, expected: 400)
        #expect(try await latencyWait(.seconds(10)) { loopback.controller.videoCursor?.image.size == NSSize(width: 28, height: 28) })
        return roundTrips
    }

    @Test(.timeLimit(.minutes(1))) func webRTCLoopbackDoesNotCountAStillSharedDisplayAsAStall() async throws {
        let loopback = try await LatencyLoopback()
        defer { loopback.close() }
        try await Task.sleep(for: .seconds(1))
        loopback.sendsFrames = false
        try await Task.sleep(for: .seconds(3))
        loopback.sendsFrames = true
        try await Task.sleep(for: .seconds(1))
        // The engine reads the statistics every second, which resolves the gap.
        try await Task.sleep(for: .seconds(1))
        let video = try #require(await loopback.controllerPeer.readStatistics().inboundVideo)
        let stalls = try #require(video.stalls)
        // Counting the still period would add three seconds. A loaded machine may still delay a frame or two.
        #expect(stalls.duration < .seconds(1), "\(stalls)")
        #expect((video.framesDecoded ?? 0) > 60)
    }

    @Test(.timeLimit(.minutes(1))) func statisticsShowWhereTheInputEchoSpentItsTime() async throws {
        var now = ContinuousClock.now
        let peer = LatencyControllerPeer { now += .milliseconds(1) }
        let connection = LatencySignalingConnection()
        defer { connection.finish() }
        let controller = ControllerSessionEngine(
            name: "MacBook", installationID: "controller", makePeer: { _, _ in peer },
            access: LatencyControllerAccess(), makeConnection: { _ in connection },
            keyboard: LatencyKeyboardTap(), keyboardCapturePreferred: false, now: { now }
        )
        controller.connect(to: "server")
        try await connection.waitForRegistration()
        let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
        try await connection.deliver(SignalingMessage(.deviceList([device])))
        try #require(await controller.requestSession(with: device))
        try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "timing", iceServers: [])))
        peer.onInput?(.opened)
        controller.setSessionWindowFocused(true)
        controller.setSessionPictureReady(true)

        let picture = CGRect(x: 0, y: 0, width: 200, height: 100)
        for (eventID, event) in [(UInt64(1), ControllerMouseEvent.down(.left, 1)), (2, .up(.left, 1))] {
            // Sending takes 1 ms, then the echo is on the way for 20 ms.
            controller.mouse(event, at: CGPoint(x: 100, y: 50), in: picture)
            now += .milliseconds(20)
            var echo = InputMessage(eventID, .echo)
            echo.receivedAt = now
            // The main thread handles the echo 2 ms after WebRTC delivered it.
            now += .milliseconds(2)
            peer.onInput?(.message(echo))
        }
        #expect(peer.inputSent.map(\.eventID) == [1, 2])
        var diagnostics = HostVideoDiagnostics(idleFrames: 0)
        diagnostics.inputTiming = HostInputTiming(echoes: 2, queueMilliseconds: 3, injectMilliseconds: 1,
                                                  echoMilliseconds: 0.5, maximumMilliseconds: 6)
        peer.onInput?(.hostVideoDiagnostics(diagnostics))

        let statistics = try #require(await controller.sampleStatistics())
        let fields = Dictionary(statistics.connectionFields(inputEchoRTT: controller.inputEchoRTT).map { ($0.label, $0.value) },
                                uniquingKeysWith: { first, _ in first })
        // Each round trip is 1 ms sending, 20 ms away and 2 ms waiting for the main thread.
        #expect(fields["输入回显平均"] == "23 毫秒")
        #expect(fields["回显·控制端发送"] == "1 毫秒")
        #expect(fields["回显·主机排队"] == "3 毫秒")
        #expect(fields["回显·主机注入"] == "1 毫秒")
        #expect(fields["回显·主机发送回显"] == "\(0.5.formatted()) 毫秒")
        #expect(fields["回显·控制端排队"] == "2 毫秒")
        // What remains of the 20 ms after the host's 4.5 ms is the network and the data channel.
        #expect(fields["回显·网络往返"] == "\(15.5.formatted()) 毫秒")
        let text = try #require(controller.sessionDiagnosticsText)
        #expect(text.contains("回显·网络往返：\(15.5.formatted()) ms"))
        #expect(text.contains("主机输入回显：2 次，排队 3 ms，注入 1 ms，发送回显 \(0.5.formatted()) ms，最长 6 ms"))
    }
}

/// One session's echo round trips, judged by percentiles. On an overloaded Mac the scheduler can hold up any
/// single echo past 80 ms, in every session, while the rest stay at a few milliseconds (DKS-582). A slow path
/// in the input code slows many echoes, and a stuck echo still fails the cap.
private struct EchoRoundTrips: CustomStringConvertible {
    private let sorted: [Duration]
    private let expected: Int

    init(_ roundTrips: [Duration], expected: Int) {
        sorted = roundTrips.sorted()
        self.expected = expected
    }

    var average: Duration { sorted.reduce(.zero, +) / sorted.count }
    var maximum: Duration { sorted[sorted.count - 1] }

    /// Nearest rank: no more than (100 - p) % of the round trips take longer.
    func percentile(_ p: Int) -> Duration { sorted[(sorted.count * p + 99) / 100 - 1] }

    var meetsTargets: Bool {
        // DKS-256: the average stays under 30 ms, and so do nearly all clicks. At most 1 % of the echoes
        // (4 of 400) may pass the 80 ms limit for two Macs on Wi-Fi, and none may take half a second.
        sorted.count == expected && average < .milliseconds(30) && percentile(95) < .milliseconds(30)
            && percentile(99) < .milliseconds(80) && maximum < .milliseconds(500)
    }

    var description: String {
        guard !sorted.isEmpty else { return "0 of \(expected) echoes" }
        func ms(_ duration: Duration) -> String {
            duration.inMilliseconds.formatted(.number.precision(.fractionLength(1)))
        }
        return "\(sorted.count) of \(expected) echoes: avg \(ms(average)) p95 \(ms(percentile(95))) "
            + "p99 \(ms(percentile(99))) max \(ms(maximum)) ms"
    }
}

@MainActor private final class LatencyLoopback {
    let connection = LatencySignalingConnection()
    let capture = LatencyCapture(size: CGSize(width: 640, height: 480))
    let controllerPeer: any HostSessionPeer & ControllerSessionPeer
    let hostPeer: any HostSessionPeer & ControllerSessionPeer
    let controller: ControllerSessionEngine
    let host: HostSessionEngine
    let video = WebRTCVideo()
    private(set) var posted: [PostedMouseEvent] = []
    private var frames: Task<Void, Never>?
    /// A still shared display: ScreenCaptureKit delivers no new frames.
    var sendsFrames = true

    init() async throws {
        WebRTCSessionFactory.initializeWebRTC()
        let factory = RTCPeerConnectionFactory(
            encoderFactory: LatencyVP8EncoderFactory(), decoderFactory: LatencyVP8DecoderFactory()
        )
        controllerPeer = try WebRTCSessionFactory(factory: factory, video: video).makePeer(iceServers: [], codec: .h264)
        hostPeer = try WebRTCSessionFactory(factory: factory).makePeer(iceServers: [], codec: .h264)
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "controller", makePeer: { [controllerPeer] _, _ in controllerPeer },
            access: LatencyControllerAccess(), makeConnection: { [connection] _ in connection },
            keyboard: LatencyKeyboardTap(), keyboardCapturePreferred: false
        )
        var inject: (PostedMouseEvent) -> Void = { _ in }
        host = HostSessionEngine(
            capture: capture, access: LatencyHostAccess(), inject: { inject($0); return true },
            cursorSource: capture, makePeer: { [hostPeer] _, _ in hostPeer }, send: connection.deliver
        )
        inject = { [weak self] in self?.posted.append($0) }
        connection.forward = { [weak host] message in try await host?.receive(message) }
        video.onPictureReadyChanged = { [weak controller] in controller?.setSessionPictureReady($0) }

        controller.connect(to: "loopback")
        try await connection.waitForRegistration()
        let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
        try await connection.deliver(SignalingMessage(.deviceList([device])))
        try #require(await controller.requestSession(with: device))
        let start = SignalingMessage(.sessionStarted(sessionID: "loopback", iceServers: []))
        try await connection.deliver(start)
        try await host.receive(start)
        try #require(await latencyWait(.seconds(8)) { self.host.state == .direct && self.controller.state == .direct })
        controller.setSessionWindowFocused(true)
        let frame = try latencyFrame(width: 640, height: 480)
        frames = Task { [weak self, capture] in
            while !Task.isCancelled {
                if self?.sendsFrames == true { try? capture.deliverFrame(frame) }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        try #require(await latencyWait(.seconds(8)) { self.video.frameAspectRatio != nil })
    }

    func close() {
        frames?.cancel()
        controllerPeer.close()
        hostPeer.close()
        connection.finish()
    }
}

@MainActor private final class LatencyCapture: DisplayCapture, CursorSource {
    let frameCounts = CaptureFrameCounts()
    var mainDisplay: SharedDisplayConfiguration?
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    let displayBounds: CGRect?
    private(set) var sample: ((CursorShape) async -> Void)?
    private var videoSink: (any SharedDisplayVideoSink)?

    init(size: CGSize) {
        mainDisplay = SharedDisplayConfiguration(id: 1, logicalSize: size, pixelSize: size)
        displayBounds = CGRect(origin: .zero, size: size)
    }

    func checkScreenRecording() async throws {}
    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration, frameRatePaused: Bool,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws { videoSink = sink }
    func stop() async { videoSink = nil }
    func setFrameRatePaused(_ paused: Bool) {}
    // The loopback keeps sending frames, so there is no still picture to resend.
    func refreshStaticFrame() {}
    func deliverFrame(_ buffer: CVPixelBuffer) throws {
        _ = videoSink?.capture(buffer, timestampNanoseconds: Int64(DispatchTime.now().uptimeNanoseconds))
    }
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

@MainActor private final class LatencyControllerPeer: ControllerSessionPeer {
    var onPathChange: PeerPathHandler?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    var onCursor: ((CursorShape) -> Void)?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    let hasInputBufferCapacity = true
    let isPointerChannelOpen = false
    let transferChannel: (any TransferChannel)? = nil
    var statistics = PeerStatistics()
    private(set) var inputSent: [InputMessage] = []
    private let onSend: () -> Void

    init(onSend: @escaping () -> Void = {}) { self.onSend = onSend }

    func sendInput(_ message: InputMessage) -> Bool {
        onSend()
        inputSent.append(message)
        return true
    }
    func sendPointer(_ message: InputMessage) -> Bool { false }
    func readStatistics() async -> PeerStatistics { statistics }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func makeAnswer() async throws -> String { "answer" }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {}
}

@MainActor private final class LatencySignalingConnection: SignalingConnection {
    private struct Delivery {
        let message: SignalingMessage
        let completion: CheckedContinuation<Void, any Error>
    }

    private let incoming = AsyncStream.makeStream(of: Delivery.self)
    private let registered = AsyncStream.makeStream(of: Void.self)
    var forward: SendSignalingMessage?

    func send(_ message: SignalingMessage) async throws { try await forward?(message) }
    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async { finish() }
    func abort() { finish() }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await register()
        registered.continuation.yield()
        for await delivery in incoming.stream {
            do {
                try await receive(delivery.message)
                delivery.completion.resume()
            } catch {
                delivery.completion.resume(throwing: error)
                throw error
            }
        }
    }

    func waitForRegistration() async throws {
        var registrations = registered.stream.makeAsyncIterator()
        try #require(await registrations.next() != nil)
    }

    func deliver(_ message: SignalingMessage) async throws {
        try await withCheckedThrowingContinuation { completion in
            if case .terminated = incoming.continuation.yield(Delivery(message: message, completion: completion)) {
                completion.resume(throwing: CancellationError())
            }
        }
    }

    func finish() { incoming.continuation.finish() }
}

@MainActor private final class LatencyKeyboardTap: KeyboardEventTap {
    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void
    ) -> Bool { true }
    func stop() {}
}

@MainActor private final class LatencyControllerAccess: ControllerPermissionAccess {
    let accessibilityGranted = true
    func requestAuthorization() {}
    func openSettings(_ url: URL) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
}

@MainActor private final class LatencyHostAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    let accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func openSettings(_ url: URL) {}
    func resetAccessibility() async -> AccessibilityResetResult { .failed }
}

private final class LatencyVP8EncoderFactory: RTCDefaultVideoEncoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoEncoderVP8.supportedCodecs() }
}

private final class LatencyVP8DecoderFactory: RTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoDecoderVP8.supportedCodecs() }
}

private func latencyFrame(width: Int, height: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    return try #require(buffer)
}

/// An uncompressed multi-resolution TIFF the size of the system arrow cursor (about 600 KB).
private func latencyCursorImage() throws -> Data {
    var representations: [NSBitmapImageRep] = []
    for pixels in [280, 140, 56, 28] {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: pixels * 4, bitsPerPixel: 32
        ))
        let bytes = try #require(bitmap.bitmapData)
        for offset in 0..<(pixels * pixels * 4) { bytes[offset] = UInt8(truncatingIfNeeded: offset &* 31 &+ pixels) }
        bitmap.size = NSSize(width: 28, height: 28)
        representations.append(bitmap)
    }
    return try #require(NSBitmapImageRep.representationOfImageReps(in: representations, using: .tiff, properties: [:]))
}

@MainActor private func latencyWait(
    _ timeout: Duration, interval: Duration = .milliseconds(10), until ready: () throws -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while try !ready() {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: interval)
    }
    return true
}
