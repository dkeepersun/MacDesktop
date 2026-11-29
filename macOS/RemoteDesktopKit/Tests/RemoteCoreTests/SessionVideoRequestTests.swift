import Foundation
import RemoteCore
import Testing
@preconcurrency import WebRTC

private let fixtureRoot = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appending(path: "protocol")

private func canonical(_ data: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
}

@Test func sessionVideoFixtureRoundTripsThroughTheInputChannel() throws {
    let data = try Data(contentsOf: fixtureRoot.appending(path: "input/sessionVideo.json"))
    var receiver = InputChannelReceiver()
    guard case .sessionVideo(let request)? = receiver.receive(data) else {
        Issue.record("Expected a session video request on the input channel")
        return
    }
    #expect(request == SessionVideoRequest(priority: .smoothness, paused: true))
    #expect(try canonical(JSONEncoder().encode(request)) == canonical(data))
}

@Test(arguments: [
    #"{"type":"sessionVideo","priority":"cinema","paused":false}"#,
    #"{"type":"sessionVideo","priority":"quality"}"#,
    #"{"type":"sessionVideo","paused":false}"#,
    #"{"type":"hostVideoDiagnostics","priority":"quality","paused":false}"#,
])
func inputChannelIgnoresMalformedSessionVideoRequests(json: String) {
    var receiver = InputChannelReceiver()
    if case .sessionVideo? = receiver.receive(Data(json.utf8)) {
        Issue.record("Accepted \(json)")
    }
}

@Test @MainActor func sessionVideoRequestUpdatesTheSenderWithoutRenegotiating() throws {
    WebRTCSessionFactory.initializeWebRTC()
    let factory = RTCPeerConnectionFactory()
    let configuration = RTCConfiguration()
    configuration.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let connection = try #require(factory.peerConnection(with: configuration, constraints: constraints, delegate: nil))
    defer { connection.close() }
    let track = factory.videoTrack(with: factory.videoSource(forScreenCast: true), trackId: "shared-display")
    let sender = try #require(connection.add(track, streamIds: ["shared-display"]))
    let video = try SharedDisplaySender(sender: sender, configuration: .lan)
    let maintainResolution = RTCDegradationPreference.maintainResolution.rawValue
    let maintainFramerate = RTCDegradationPreference.maintainFramerate.rawValue

    #expect(sender.parameters.degradationPreference?.intValue == maintainResolution)
    #expect(sender.parameters.encodings.first?.isActive == true)

    video.apply(SessionVideoRequest(priority: .smoothness, paused: false))
    #expect(sender.parameters.degradationPreference?.intValue == maintainFramerate)
    #expect(sender.parameters.encodings.first?.isActive == true)
    #expect(sender.parameters.encodings.first?.maxFramerate?.intValue == 60)

    video.apply(SessionVideoRequest(priority: .smoothness, paused: true))
    #expect(sender.parameters.encodings.first?.isActive == false)

    // Reactivating the encoding restarts the stream, which libwebrtc begins with a key frame.
    video.apply(SessionVideoRequest(priority: .quality, paused: false))
    #expect(sender.parameters.degradationPreference?.intValue == maintainResolution)
    #expect(sender.parameters.encodings.first?.isActive == true)
    #expect(connection.signalingState == .stable)
}
