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

@Test func fullScreenMatchRequestRoundTripsAndFitsAHostThatIgnoresIt() throws {
    let data = try Data(contentsOf: fixtureRoot.appending(path: "input/sessionVideo-matchScreen.json"))
    var receiver = InputChannelReceiver()
    guard case .sessionVideo(let request)? = receiver.receive(data) else {
        Issue.record("Expected a session video request with the controller's full-screen picture")
        return
    }
    let screen = ControllerScreen(width: 1512, height: 950, scale: 2)
    #expect(request == SessionVideoRequest(priority: .quality, paused: false, matchScreen: screen))
    #expect(try canonical(JSONEncoder().encode(request)) == canonical(data))

    // Hosts before DKS-269 decode the same frame, ignore the unknown field and drop frames over 256 bytes.
    let largest = SessionVideoRequest(priority: .smoothness, paused: false, matchScreen: ControllerScreen(
        width: 16_383.123456789, height: 10_239.987654321, scale: 7.999999999
    ))
    #expect(try JSONEncoder().encode(largest).count <= 256)
}

@Test func hostReportsItsFullScreenMatchInTheDiagnosticsFrame() throws {
    let data = try Data(contentsOf: fixtureRoot.appending(path: "input/hostVideoDiagnostics-display-match.json"))
    var receiver = InputChannelReceiver()
    guard case .hostVideoDiagnostics(let sample)? = receiver.receive(data) else {
        Issue.record("Expected host diagnostics with the full-screen match")
        return
    }
    #expect(sample.displayMatch == HostDisplayMatch(.switched, width: 1440, height: 900, hiDPI: true))
    #expect(sample.diagnosticLines.last == "主机分辨率匹配：已切换到 1440×900（HiDPI）")
    #expect(try canonical(JSONEncoder().encode(sample)) == canonical(data))
    // Controllers drop diagnostics frames over 1 KiB; the largest frame still fits.
    #expect(try JSONEncoder().encode(sample).count <= 1_024)

    // A result from a newer host still leaves the rest of the frame readable.
    let newer = Data(#"{"type":"hostVideoDiagnostics","idleFrames":1,"displayMatch":{"result":"virtualDisplay"}}"#.utf8)
    guard case .hostVideoDiagnostics(let future)? = receiver.receive(newer) else {
        Issue.record("Expected a newer host's diagnostics to decode")
        return
    }
    #expect(future.idleFrames == 1)
    #expect(future.displayMatch == HostDisplayMatch(.other))
}

@Test(arguments: [
    ControllerScreen(width: 1512, height: 950, scale: 2),
    ControllerScreen(width: 1, height: 1, scale: 1),
])
func usableControllerScreens(screen: ControllerScreen) {
    #expect(screen.isValid)
}

@Test(arguments: [
    ControllerScreen(width: 0, height: 950, scale: 2),
    ControllerScreen(width: 1512, height: .infinity, scale: 2),
    ControllerScreen(width: 1512, height: 950, scale: .nan),
    ControllerScreen(width: 1512, height: 950, scale: 0.5),
    ControllerScreen(width: 20_000, height: 950, scale: 2),
])
func unusableControllerScreens(screen: ControllerScreen) {
    #expect(!screen.isValid)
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
