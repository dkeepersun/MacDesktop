import Foundation
import RemoteCore
import Testing

@Test @MainActor func offerAndAnswerPreferHighThenBaselineFor1080p60() async throws {
    let hostFactory = WebRTCSessionFactory()
    let controllerFactory = WebRTCSessionFactory()
    let host = try hostFactory.makePeer(iceServers: [], codec: .h264)
    let controller = try controllerFactory.makePeer(iceServers: [], codec: .h264)
    defer {
        host.close()
        controller.close()
    }
    _ = try host.addSharedDisplayTrack()
    let offer = try await host.makeOffer()
    try await controller.setRemoteDescription(offer, type: .offer)
    let answer = try await controller.makeAnswer()
    try await host.setRemoteDescription(answer, type: .answer)

    for (description, sdp) in [("offer", offer), ("answer", answer)] {
        let lines = sdp.split(whereSeparator: \.isNewline)
        let video = try #require(lines.first { $0.hasPrefix("m=video ") })
        var profiles: [Substring] = []
        for payload in video.split(separator: " ").dropFirst(3) {
            let mapping = try #require(lines.first { $0.hasPrefix("a=rtpmap:\(payload) ") })
            let codec = try #require(mapping.split(separator: " ").last)
            if ["rtx/90000", "red/90000", "ulpfec/90000"].contains(codec.lowercased()) { continue }
            #expect(codec == "H264/90000")
            let format = try #require(lines.first { $0.hasPrefix("a=fmtp:\(payload) ") })
            let key = try #require(format.range(of: "profile-level-id="))
            profiles.append(format[key.upperBound...].prefix { $0.isHexDigit })
        }
        #expect(profiles == ["640c2a", "42e02a"], "\(description) profiles in payload preference order")
    }
}

@Test @MainActor func selectedLocalCandidatePairReportsDirectOnBothPeers() async throws {
    let factory = WebRTCSessionFactory()
    let host = try factory.makePeer(iceServers: [], codec: .h264)
    let controller = try factory.makePeer(iceServers: [], codec: .h264)
    defer {
        host.close()
        controller.close()
    }
    var hostDirect = false
    var controllerDirect = false
    host.onConnectionChange = { if case .direct = $0 { hostDirect = true } }
    controller.onConnectionChange = { if case .direct = $0 { controllerDirect = true } }
    try host.createDataChannel(label: "input")
    let offer = try await host.makeOffer()
    try await controller.setRemoteDescription(offer, type: .offer)
    let answer = try await controller.makeAnswer()
    try await host.setRemoteDescription(answer, type: .answer)
    let toController = Task {
        for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) }
    }
    let toHost = Task {
        for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) }
    }
    defer { toController.cancel(); toHost.cancel() }
    let deadline = ContinuousClock.now + .seconds(8)
    while !(hostDirect && controllerDirect), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(hostDirect && controllerDirect)
}
