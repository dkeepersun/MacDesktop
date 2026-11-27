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
    _ = try host.addSharedDisplayTrack(configuration: .lan)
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
