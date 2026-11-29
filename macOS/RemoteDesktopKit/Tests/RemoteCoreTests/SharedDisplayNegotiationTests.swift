import CoreVideo
import Foundation
import MetalKit
import RemoteCore
import Synchronization
import Testing
@preconcurrency import WebRTC

@Test @MainActor func senderPreservesResolutionAndOnlySetsAFloorForPrivateHostPairs() throws {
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
    let video = try SharedDisplaySender(sender: sender, configuration: .lan)

    #expect(sender.parameters.degradationPreference?.intValue == RTCDegradationPreference.maintainResolution.rawValue)
    #expect(sender.parameters.encodings.first?.networkPriority == .high)
    #expect(sender.parameters.encodings.first?.bitratePriority == 4)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
    #expect(sender.parameters.encodings.first?.maxBitrateBps?.intValue == 15_000_000)
    #expect(sender.parameters.encodings.first?.maxFramerate?.intValue == 60)

    video.updateBitrateFloor(for: .init(localType: .host, remoteType: .host, roundTripTimeSeconds: 0.01))
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
    #expect(sender.parameters.encodings.first?.scaleResolutionDownBy?.doubleValue == 1)

    func expectBitrateFloor(
        local: String, remote: String, localType: String = "host", remoteType: String = "host",
        localVPN: NSNumber? = nil, expectedLAN: Bool
    ) {
        var localCandidate: [String: NSObject] = ["candidateType": localType as NSString, "address": local as NSString]
        localCandidate["vpn"] = localVPN
        let pair = PeerStatistics.CandidatePair(
            local: localCandidate,
            remote: ["candidateType": remoteType as NSString, "address": remote as NSString],
            roundTripTimeSeconds: 0.01
        )
        video.updateBitrateFloor(for: pair)
        let encoding = sender.parameters.encodings.first
        let expectedFloor: Int? = expectedLAN ? 4_000_000 : nil
        let context = "\(localType) \(local) ↔ \(remoteType) \(remote)"
        #expect(encoding?.minBitrateBps?.intValue == expectedFloor, "\(context)")
        #expect(encoding?.scaleResolutionDownBy?.doubleValue == 1, "\(context)")
    }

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
        expectBitrateFloor(local: local, remote: remote, expectedLAN: expectedLAN)
    }
    for (localType, remoteType, expectedLAN) in [
        ("srflx", "host", false),
        ("host", "relay", false),
        ("host", "host", true),
    ] {
        expectBitrateFloor(
            local: "10.0.0.1", remote: "10.0.0.2", localType: localType, remoteType: remoteType,
            localVPN: NSNumber(value: true), expectedLAN: expectedLAN
        )
    }
    video.updateBitrateFloor(for: nil)
    #expect(sender.parameters.encodings.first?.minBitrateBps == nil)
}

@Test @MainActor func metalRendererUses60FPSBeforeItHasAScreen() throws {
    let renderer = SharedDisplayRenderer(frame: .zero)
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
            if description == "offer" {
                #expect(format.split(separator: ";").contains("x-google-start-bitrate=4000"))
            }
            let key = try #require(format.range(of: "profile-level-id="))
            profiles.append(format[key.upperBound...].prefix { $0.isHexDigit })
        }
        #expect(profiles == ["640c2a", "42e02a"], "\(description) profiles in payload preference order")
    }
    #expect(offer.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("a=ssrc-group:FEC-FR ") })
}

@Test @MainActor func hostAppliesFourMegabitStartBitrateWhenControllerOmitsIt() async throws {
    WebRTCSessionFactory.initializeWebRTC()
    let nativeFactory = RecordingPeerConnectionFactory(
        encoderFactory: RTCVideoEncoderFactoryH264(), decoderFactory: RTCVideoDecoderFactoryH264()
    )
    let host = try WebRTCSessionFactory(factory: nativeFactory).makePeer(iceServers: [], codec: .h264)
    let controller = try WebRTCSessionFactory().makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }
    _ = try host.addSharedDisplayTrack(configuration: .lan)
    try host.createDataChannel(label: "input")

    let offer = try await host.makeOffer()
    try await controller.setRemoteDescription(offer, type: .offer)
    // An older controller can omit the hint in its answer.
    let answer = try await controller.makeAnswer().replacingOccurrences(of: ";x-google-start-bitrate=4000", with: "")
    #expect(!answer.contains("x-google-start-bitrate"))
    try await host.setRemoteDescription(answer, type: .answer)
    let appliedAnswer = try #require(nativeFactory.connection?.remoteDescription?.sdp)
    #expect(appliedAnswer.split(whereSeparator: \.isNewline).contains {
        $0.hasPrefix("a=fmtp:") && $0.split(separator: ";").contains("x-google-start-bitrate=4000")
    })
}

private final class RecordingPeerConnectionFactory: RTCPeerConnectionFactory {
    private(set) var connection: RTCPeerConnection?

    override func peerConnection(
        with configuration: RTCConfiguration, constraints: RTCMediaConstraints,
        delegate: (any RTCPeerConnectionDelegate)?
    ) -> RTCPeerConnection? {
        let connection = super.peerConnection(with: configuration, constraints: constraints, delegate: delegate)
        self.connection = connection
        return connection
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func loopbackEnablesRefinementReceiptsOnlyWithASupportingController(legacyController: Bool) async throws {
    let factory = WebRTCSessionFactory()
    let controllerFactory = legacyController
        ? WebRTCSessionFactory(factory: RTCPeerConnectionFactory(
            encoderFactory: RTCVideoEncoderFactoryH264(), decoderFactory: RTCVideoDecoderFactoryH264()
        ))
        : factory
    let host = try factory.makePeer(iceServers: [], codec: .h264)
    let controller = try controllerFactory.makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }
    let sink = try host.addSharedDisplayTrack(configuration: .lan)
    #expect(!sink.confirmsRefinementDelivery)
    try host.createDataChannel(label: "input")
    var inputIsOpen = false
    controller.onInput = { if case .opened = $0 { inputIsOpen = true } }
    try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
    try await host.setRemoteDescription(controller.makeAnswer(), type: .answer)
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    defer { hostICE.cancel(); controllerICE.cancel() }
    let deadline = ContinuousClock.now + .seconds(5)
    while (!inputIsOpen || (!legacyController && !sink.confirmsRefinementDelivery)), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(inputIsOpen)
    #expect(sink.confirmsRefinementDelivery == !legacyController)
    host.close()
    #expect(!sink.confirmsRefinementDelivery)
}

@Test(
    .timeLimit(.minutes(1)),
    .enabled(if: ProcessInfo.processInfo.environment["CODEX_SANDBOX"] != "seatbelt",
             "VideoToolbox cannot create a compression session in the Codex sandbox")
)
@MainActor func loopbackConfirmsRefreshThroughTheHostH264Encoder() async throws {
    let host = try WebRTCSessionFactory.monitoringHostEncoder().makePeer(iceServers: [], codec: .h264)
    let controller = try WebRTCSessionFactory().makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }
    let sink = try host.addSharedDisplayTrack(configuration: .lan)
    try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
    try await host.setRemoteDescription(controller.makeAnswer(), type: .answer)
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    defer { hostICE.cancel(); controllerICE.cancel() }

    var frame: CVPixelBuffer?
    try #require(CVPixelBufferCreate(
        nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &frame
    ) == kCVReturnSuccess)
    let buffer = try #require(frame)
    // The host stops refining once the encoder reports a low enough QP, so the callback carries it.
    let encodedQP = Mutex<Int??>(nil)
    let deadline = ContinuousClock.now + .seconds(8)
    while encodedQP.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
        sink.capture(buffer, timestampNanoseconds: Int64(DispatchTime.now().uptimeNanoseconds)) { qp in
            encodedQP.withLock { $0 = qp }
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    let qp = try #require(encodedQP.withLock { $0 })
    #expect(qp.map { (0...51).contains($0) } == true)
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
}
