import Foundation
import AppKit
import CoreVideo
@testable import HostCore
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
    let host = HostSessionEngine(capture: capture, makePeer: { servers, codec in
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
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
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
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    #expect(capture.sink == nil)
    #expect(peer.steps.last == "close")
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsOfferBeforeBufferedLocalCandidate() async throws {
    let candidate = ICECandidate(candidate: "local", sdpMid: "0", sdpMLineIndex: 0)
    let peer = OfferPeer(localCandidates: AsyncStream { output in
        output.yield(candidate)
        output.finish()
    })
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    let host = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { message in
        messages.continuation.yield(message)
    })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer")))
    #expect(await sent.next() == SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    await host.close()
}

@MainActor private final class OfferPeer: HostSessionPeer {
    var acceptsCursor = true
    var shapes: [CursorShape] = []
    func sendCursor(_ shape: CursorShape) -> Bool {
        guard acceptsCursor else { return false }
        shapes.append(shape)
        return true
    }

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
    func close() { steps.append("close") }

    private enum UnexpectedCall: Error {
        case makeAnswer
    }
}

private final class VideoSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {}
}

@MainActor private final class Capture: DisplayCapture {
    var sink: (any SharedDisplayVideoSink)?

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        sink = nil
    }
}

@MainActor private final class FakeCursorSource: CursorSource {
    var sample: ((CursorShape) async -> Void)?
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

@Test @MainActor func hostSendsEachImageOncePerSession() async throws {
    let peer = OfferPeer()
    let source = FakeCursorSource()
    let host = HostSessionEngine(capture: Capture(), cursorSource: source, makePeer: { _, _ in peer }, send: { _ in })
    let bitmap = Data([1, 2, 3])
    let arrow = CursorShape(hash: "arrow", hotSpotX: 4, hotSpotY: 9, image: bitmap)
    let text = CursorShape(hash: "text", hotSpotX: 3, hotSpotY: 1, image: Data([8]))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "one", iceServers: [])))
    peer.acceptsCursor = false
    await source.sample?(arrow)
    peer.acceptsCursor = true
    for shape in [arrow, arrow, text, arrow] { await source.sample?(shape) }
    await source.sample?(CursorShape(hash: "arrow", hotSpotX: 5, hotSpotY: 2, image: bitmap))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "one", reason: .controllerDisconnected)))
    #expect(source.sample == nil)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "two", iceServers: [])))
    await source.sample?(arrow)
    #expect(peer.shapes.map(\.hash) == ["arrow", "text", "arrow", "arrow", "arrow"])
    #expect(peer.shapes.map(\.hotSpotX) == [4, 3, 4, 5, 4])
    #expect(peer.shapes.map(\.hotSpotY) == [9, 1, 9, 2, 9])
    #expect(peer.shapes.map(\.image) == [bitmap, Data([8]), nil, nil, bitmap])
    await host.close()
}

@Test @MainActor func retinaCursorRetainsPointSizeAndPixelDetail() throws {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 256, bitsPerPixel: 32
    ))
    let image = NSImage(size: NSSize(width: 32, height: 32))
    image.addRepresentation(bitmap)
    let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 24, y: 24))
    let shape = try #require(SystemCursorSource().shape(for: cursor))
    let bytes = try #require(shape.image)
    let decoded = try #require(NSImage(data: bytes))
    #expect(decoded.size == NSSize(width: 32, height: 32))
    #expect(decoded.representations.first?.pixelsWide == 64)
    #expect(shape.hotSpotX == 24 && shape.hotSpotY == 24)
}
