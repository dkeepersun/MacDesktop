import CoreVideo
import Foundation
import MetalKit
import RemoteCore
import Synchronization
import Testing
@preconcurrency import WebRTC

@Test @MainActor func senderPrefersFramerateAndOnlyUsesABitrateFloorForConfirmedLAN() throws {
    WebRTCSessionFactory.initializeWebRTC()
    let factory = RTCPeerConnectionFactory()
    let configuration = RTCConfiguration()
    configuration.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let connection = try #require(factory.peerConnection(with: configuration, constraints: constraints, delegate: nil))
    defer { connection.close() }
    let source = factory.videoSource(forScreenCast: true)
    let track = factory.videoTrack(with: source, trackId: "shared-display")
    let sender = try #require(connection.add(track, streamIds: ["shared-display"]))
    var video = try SharedDisplaySender(sender: sender, configuration: .lan)
    let start = ContinuousClock.now

    #expect(
        sender.parameters.degradationPreference?.intValue == RTCDegradationPreference.maintainFramerateAndResolution.rawValue
    )
    #expect(sender.parameters.encodings.first?.networkPriority == .high)
    #expect(sender.parameters.encodings.first?.bitratePriority == 4)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
    #expect(sender.parameters.encodings.first?.maxBitrateBps?.intValue == 15_000_000)
    #expect(sender.parameters.encodings.first?.maxFramerate?.intValue == 60)

    video.update(pair: .init(localType: .host, remoteType: .host, roundTripTimeSeconds: 0.01,
                             availableOutgoingBitrate: 3_200_000, id: "unconfirmed"), now: start)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)

    let hostAddresses: [(String, String, Bool)] = [
        ("192.168.4.10", "192.168.4.20", true),
        ("192.168.4.10", "192.168.6.20", true),
        ("10.0.0.1", "172.16.0.1", true),
        ("172.31.255.254", "169.254.1.1", true),
        ("fc00::10", "fd00::20", true),
        ("fe80::10", "febf::20", true),
        ("2606:4700:1:2::10", "2606:4700:1:2::20", false),
        ("2001:0db8:1:2::10", "2001:db8:1:2::20", false),
        ("192.168.4.10", "8.8.8.8", false),
        ("2606:4700:1:2::10", "fd00::20", false),
        ("10.0.0.1", "172.15.255.254", false),
        ("172.32.0.1", "10.0.0.1", false),
        ("169.253.1.1", "169.254.1.1", false),
        ("169.254.1.1", "169.255.1.1", false),
        ("fe7f::10", "fe80::20", false),
        ("febf::10", "fec0::20", false),
        ("192.168.4.10", "::ffff:192.168.4.20", false),
        ("192.168.4.10", "unavailable.local", false),
    ]
    for (local, remote, expectedLAN) in hostAddresses {
        let pair = PeerStatistics.CandidatePair(
            local: ["candidateType": "host" as NSString, "address": local as NSString],
            remote: ["candidateType": "host" as NSString, "address": remote as NSString],
            roundTripTimeSeconds: 0.01, availableOutgoingBitrate: 3_200_000,
            id: "\(local)-\(remote)", selectionChangeCount: 1
        )
        #expect(pair.path == .direct)
        video.update(pair: pair, now: start)
        let expectedFloor: Int? = expectedLAN ? 4_000_000 : nil
        let expectedScale: Double = expectedLAN ? 1 : 2
        #expect(sender.parameters.encodings.first?.minBitrateBps?.intValue == expectedFloor, "\(local) ↔ \(remote)")
        #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == expectedScale, "\(local) ↔ \(remote)")
    }
    for (localType, remoteType, expectedLAN) in [
        ("srflx", "host", false),
        ("host", "relay", false),
        ("host", "host", true),
    ] {
        let pair = PeerStatistics.CandidatePair(
            local: ["candidateType": localType as NSString, "address": "10.0.0.1" as NSString,
                    "vpn": NSNumber(value: true)],
            remote: ["candidateType": remoteType as NSString, "address": "10.0.0.2" as NSString],
            roundTripTimeSeconds: 0.01, availableOutgoingBitrate: 3_200_000,
            id: "\(localType)-\(remoteType)", selectionChangeCount: 1
        )
        video.update(pair: pair, now: start)
        let expectedFloor: Int? = expectedLAN ? 4_000_000 : nil
        let expectedScale: Double = expectedLAN ? 1 : 2
        #expect(sender.parameters.encodings.first?.minBitrateBps?.intValue == expectedFloor, "\(localType) ↔ \(remoteType)")
        #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == expectedScale, "\(localType) ↔ \(remoteType)")
    }
    video.update(pair: nil, now: start)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)

    let restricted = PeerStatistics.CandidatePair(localType: .host, remoteType: .relay, roundTripTimeSeconds: 0.15,
                                                  availableOutgoingBitrate: 3_200_000, id: "relay", selectionChangeCount: 1)
    video.update(pair: restricted, now: start + .seconds(1))
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)

    let recovered = PeerStatistics.CandidatePair(
        local: ["candidateType": "host" as NSString, "address": "2001:db8:1:2::10" as NSString],
        remote: ["candidateType": "host" as NSString, "address": "2001:db8:1:3::20" as NSString],
        roundTripTimeSeconds: 0.07, availableOutgoingBitrate: 12_000_000,
        id: "direct", selectionChangeCount: 1
    )
    video.update(pair: recovered, now: start + .seconds(2))
    video.update(pair: restricted, now: start + .seconds(3))
    for second in 4...8 { video.update(pair: recovered, now: start + .seconds(second)) }
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)
    video.update(pair: recovered, now: start + .seconds(9))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1.5)
    for second in 10...15 { video.update(pair: recovered, now: start + .seconds(second)) }
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)

    video.update(pair: restricted, now: start + .seconds(16))
    video.update(pair: recovered, now: start + .seconds(17))
    video.update(pair: recovered, now: start + .seconds(22))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)

    video.update(pair: restricted, now: start + .seconds(23))
    for second in 24...28 { video.update(pair: recovered, now: start + .seconds(second)) }
    let recoveredRelay = PeerStatistics.CandidatePair(localType: .host, remoteType: .relay,
                                                      roundTripTimeSeconds: 0.15, availableOutgoingBitrate: 12_000_000,
                                                      id: "relay", selectionChangeCount: 2)
    video.update(pair: recoveredRelay, now: start + .seconds(29))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)
    for second in 30...33 { video.update(pair: recoveredRelay, now: start + .seconds(second)) }
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)
    video.update(pair: recoveredRelay, now: start + .seconds(34))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1.5)

    for second in 35...39 { video.update(pair: recoveredRelay, now: start + .seconds(second)) }
    let alternateRelay = PeerStatistics.CandidatePair(localType: .host, remoteType: .relay,
                                                      roundTripTimeSeconds: 0.15, availableOutgoingBitrate: 12_000_000,
                                                      id: "alternate-relay", selectionChangeCount: 3)
    video.update(pair: alternateRelay, now: start + .seconds(40))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1.5)
    for second in 41...45 { video.update(pair: alternateRelay, now: start + .seconds(second)) }
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1)

    video.update(pair: restricted, now: start + .seconds(46))
    for second in 47...51 { video.update(pair: alternateRelay, now: start + .seconds(second)) }
    // ICE switched away and back between reports, leaving the same sampled candidate-pair ID.
    let reselectedRelay = PeerStatistics.CandidatePair(localType: .host, remoteType: .relay,
                                                       roundTripTimeSeconds: 0.15, availableOutgoingBitrate: 12_000_000,
                                                       id: "alternate-relay", selectionChangeCount: 5)
    for second in 52...56 {
        video.update(pair: reselectedRelay, now: start + .seconds(second))
        #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 2)
    }
    video.update(pair: reselectedRelay, now: start + .seconds(57))
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1.5)
}

@Test(.timeLimit(.minutes(1))) func receivedResolutionFollowsBandwidthRecoveryOnTheSelectedPath() async throws {
    await WebRTCSessionFactory.initializeWebRTC()
    let factory = RTCPeerConnectionFactory(
        encoderFactory: SoftwareVideoEncoderFactory(), decoderFactory: SoftwareVideoDecoderFactory()
    )
    let configuration = RTCConfiguration()
    configuration.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let host = try #require(factory.peerConnection(with: configuration, constraints: constraints, delegate: nil))
    let controller = try #require(factory.peerConnection(with: configuration, constraints: constraints, delegate: nil))
    defer {
        host.close()
        controller.close()
    }

    // VP8 can run without VideoToolbox in CI. Camera mode exposes its native QP
    // scaler, which H.264 also exposes for screen sharing.
    let source = factory.videoSource(forScreenCast: false)
    let capturer = RTCVideoCapturer(delegate: source)
    let track = factory.videoTrack(with: source, trackId: "shared-display")
    let sender = try #require(host.add(track, streamIds: ["shared-display"]))
    let sample = try await MainActor.run {
        var video = try SharedDisplaySender(sender: sender, configuration: .lan)
        let start = ContinuousClock.now
        return { @MainActor @Sendable (bitrate: Double, path: String, changes: UInt32, second: Int) in
            video.update(pair: .init(localType: .host, remoteType: .serverReflexive, roundTripTimeSeconds: 0.08,
                                     availableOutgoingBitrate: bitrate, id: path, selectionChangeCount: changes),
                         now: start + .seconds(second))
        }
    }
    await sample(3_200_000, "direct", 1, 0)
    try #require(host.setBweMinBitrateBps(350_000, currentBitrateBps: 350_000, maxBitrateBps: 350_000))

    try await host.setLocalDescription(host.offer(for: constraints))
    try await controller.setRemoteDescription(gatheredDescription(host))
    let receivedTrack = try #require(controller.receivers.compactMap { $0.track as? RTCVideoTrack }.first)
    let frames = ReceivedFrameSizes()
    receivedTrack.add(frames)
    defer { receivedTrack.remove(frames) }
    try await controller.setLocalDescription(controller.answer(for: constraints))
    try await host.setRemoteDescription(gatheredDescription(controller))

    let noisy = try (1...4).map { try resolutionTestBuffer(noiseSeed: UInt32($0)) }
    let flat = try resolutionTestBuffer(noiseSeed: nil)
    let half = CGSize(width: 960, height: 540)
    let twoThirds = CGSize(width: 1280, height: 720)
    func receive(_ buffers: [CVPixelBuffer], during duration: Duration) async throws -> Set<CGSize> {
        frames.takeSizes()
        let deadline = ContinuousClock.now + duration
        var index = 0
        while ContinuousClock.now < deadline {
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffers[index % buffers.count]),
                                      rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
            source.capturer(capturer, didCapture: frame)
            index += 1
            try await Task.sleep(for: .milliseconds(16))
        }
        return frames.takeSizes()
    }
    let initial = try await receive([flat], during: .seconds(4))
    #expect(initial == [half])
    let underPressure = try await receive(noisy, during: .seconds(5))
    #expect(underPressure == [half])
    await sample(3_200_000, "direct", 1, 7)
    let afterPressure = try await receive([flat], during: .seconds(6))
    #expect(afterPressure == [half])

    for second in 8...12 { await sample(12_000_000, "direct", 1, second) }
    await sample(12_000_000, "alternate", 2, 13)
    let afterSwitch = try await receive([flat], during: .seconds(1))
    #expect(afterSwitch == [half])
    for second in 14...17 { await sample(12_000_000, "alternate", 2, second) }
    let beforeRecovery = try await receive([flat], during: .seconds(1))
    #expect(beforeRecovery == [half])
    await sample(12_000_000, "alternate", 2, 18)
    let afterRecovery = try await receive([flat], during: .seconds(2))
    #expect(afterRecovery.contains(twoThirds))
    #expect(afterRecovery.isSubset(of: [half, twoThirds]))
}

private final class SoftwareVideoEncoderFactory: RTCDefaultVideoEncoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoEncoderVP8.supportedCodecs() }
}

private final class SoftwareVideoDecoderFactory: RTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoEncoderVP8.supportedCodecs() }
}

private final class ReceivedFrameSizes: NSObject, RTCVideoRenderer, Sendable {
    private let sizes = Mutex(Set<CGSize>())

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        sizes.withLock { _ = $0.insert(CGSize(width: Int(frame.width), height: Int(frame.height))) }
    }

    @discardableResult func takeSizes() -> Set<CGSize> {
        sizes.withLock {
            let observed = $0
            $0.removeAll()
            return observed
        }
    }
}

private func gatheredDescription(_ peer: RTCPeerConnection) async throws -> RTCSessionDescription {
    let deadline = ContinuousClock.now + .seconds(5)
    while peer.iceGatheringState != .complete, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(peer.iceGatheringState == .complete)
    return try #require(peer.localDescription)
}

private func resolutionTestBuffer(noiseSeed: UInt32?) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    let frame = try #require(buffer)
    CVPixelBufferLockBaseAddress(frame, [])
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    let pixels = try #require(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt32.self)
    let stride = CVPixelBufferGetBytesPerRow(frame) / MemoryLayout<UInt32>.stride
    var random = noiseSeed ?? 0
    for row in 0..<1080 {
        for column in 0..<1920 {
            if noiseSeed != nil {
                random = 1_664_525 &* random &+ 1_013_904_223
            }
            pixels[row * stride + column] = 0xff00_0000 | (random >> 8)
        }
    }
    return frame
}

@Test @MainActor func metalRendererUses60FPSBeforeItHasAScreen() throws {
    let renderer = SharedDisplayRenderer(frame: .zero)
    if renderer.drawingView == nil {
        // The sandbox can hide GPU devices from the native renderer.
        renderer.addSubview(MTKView(frame: .zero, device: nil))
    }
    let drawingView = try #require(renderer.drawingView)
    drawingView.preferredFramesPerSecond = 30
    renderer.viewDidMoveToWindow()
    #expect(drawingView.preferredFramesPerSecond == 60)
    #expect(!drawingView.isPaused)
    #expect(!drawingView.enableSetNeedsDisplay)
}

@Test @MainActor func offerAndAnswerPreferHighThenBaselineFor1080p60() async throws {
    let hostFactory = WebRTCSessionFactory()
    let controllerFactory = WebRTCSessionFactory()
    let host = try hostFactory.makePeer(iceServers: [], codec: .h264)
    let controller = try controllerFactory.makePeer(iceServers: [], codec: .h264)
    defer {
        host.close()
        controller.close()
    }
    _ = try host.addSharedDisplayTrack(configuration: .lan)
    try host.createDataChannel(label: "input")
    let offer = try await host.makeOffer()
    try await controller.setRemoteDescription(offer, type: .offer)
    let answer = try await controller.makeAnswer()
    try await host.setRemoteDescription(answer, type: .answer)

    for (description, sdp) in [("offer", offer), ("answer", answer)] {
        let lines = sdp.split(whereSeparator: \.isNewline)
        let video = try #require(lines.first { $0.hasPrefix("m=video ") })
        #expect(lines.contains { $0.hasPrefix("a=rtpmap:") && $0.hasSuffix(" flexfec-03/90000") })
        #expect(lines.contains { $0.hasPrefix("a=extmap:") && $0.hasSuffix(" http://www.webrtc.org/experiments/rtp-hdrext/playout-delay") })
        var profiles: [Substring] = []
        for payload in video.split(separator: " ").dropFirst(3) {
            let mapping = try #require(lines.first { $0.hasPrefix("a=rtpmap:\(payload) ") })
            let codec = try #require(mapping.split(separator: " ").last)
            if ["rtx/90000", "red/90000", "ulpfec/90000", "flexfec-03/90000"].contains(codec.lowercased()) { continue }
            #expect(codec == "H264/90000")
            #expect(lines.contains("a=rtcp-fb:\(payload) nack"[...]))
            let rtx = try #require(lines.first { $0.hasPrefix("a=fmtp:") && $0.hasSuffix(" apt=\(payload)") })
            let rtxPayload = rtx.dropFirst("a=fmtp:".count).prefix { $0 != " " }
            #expect(lines.contains("a=rtpmap:\(rtxPayload) rtx/90000"[...]))
            let format = try #require(lines.first { $0.hasPrefix("a=fmtp:\(payload) ") })
            let key = try #require(format.range(of: "profile-level-id="))
            profiles.append(format[key.upperBound...].prefix { $0.isHexDigit })
        }
        #expect(profiles == ["640c2a", "42e02a"], "\(description) profiles in payload preference order")
    }
    #expect(offer.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("a=ssrc-group:FEC-FR ") })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func loopbackOpensInputOnlyWithValidDTLS(invalidFingerprint: Bool) async throws {
    enum Event: Hashable { case hostDirect, controllerDirect, hostInputOpened, hostFailed }
    let factory = WebRTCSessionFactory()
    let host = try factory.makePeer(iceServers: [], codec: .h264)
    let controller = try factory.makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }
    let events = AsyncStream.makeStream(of: Event.self)
    host.onPathChange = {
        if case .direct = $0 { events.continuation.yield(.hostDirect) }
        if case .failed = $0 { events.continuation.yield(.hostFailed) }
    }
    controller.onPathChange = { if case .direct = $0 { events.continuation.yield(.controllerDirect) } }
    host.onInput = { if case .opened = $0 { events.continuation.yield(.hostInputOpened) } }
    try host.createDataChannel(label: "input")
    try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
    var answer = try await controller.makeAnswer()
    if invalidFingerprint {
        // Change a certificate digest byte while leaving the ICE credentials intact.
        let byte = try #require(answer.range(of: "(?<=a=fingerprint:sha-256 )[0-9A-Fa-f]{2}(?=:)",
                                             options: .regularExpression))
        answer.replaceSubrange(byte, with: answer[byte] == "00" ? "FF" : "00")
    }
    try await host.setRemoteDescription(answer, type: .answer)
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    defer { hostICE.cancel(); controllerICE.cancel() }
    let deadline = Task {
        try await Task.sleep(for: .seconds(8))
        events.continuation.finish()
    }
    defer { deadline.cancel() }
    var expected: Set<Event> = [.hostDirect, .controllerDirect]
    expected.insert(invalidFingerprint ? .hostFailed : .hostInputOpened)
    var observed: Set<Event> = []
    for await event in events.stream {
        observed.insert(event)
        if observed.isSuperset(of: expected) { break }
    }
    #expect(observed == expected)
    if observed == expected && !invalidFingerprint {
        let report = await host.readStatistics()
        #expect(report.selectedCandidatePair?.id?.isEmpty == false)
        let selectionChangeCount = try #require(report.selectedCandidatePair?.selectionChangeCount)
        #expect(selectionChangeCount > 0)
    }
}
