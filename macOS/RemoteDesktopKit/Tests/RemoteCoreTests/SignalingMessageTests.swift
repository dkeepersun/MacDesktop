import CoreGraphics
import Foundation
import RemoteCore
import Testing

var protocolFixtureRoot: URL {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }
    return repository.appending(path: "protocol")
}

@Test func sharedSignalingFixturesRoundTrip() throws {
    let directory = protocolFixtureRoot.appending(path: "signaling", directoryHint: .isDirectory)
    let fixtures = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }

    var kinds: Set<SignalingMessage.Kind> = []
    for fixture in fixtures {
        let input = try Data(contentsOf: fixture)
        let message = try JSONDecoder().decode(SignalingMessage.self, from: input)
        let output = try JSONEncoder().encode(message)
        kinds.insert(message.kind)
        #expect(try canonicalJSON(input) == canonicalJSON(output), "\(fixture.lastPathComponent)")
    }
    #expect(kinds == Set(SignalingMessage.Kind.allCases))
}

@Test(arguments: [
    SignalingMessage.Payload.registerHost(name: "Mac mini", installationID: "host-1"),
    .registerController(name: "MacBook", installationID: "controller-1"),
    .registerControllerTest(name: "MacBook", installationID: "controller-1"),
])
func registrationCarriesProtocolVersion(payload: SignalingMessage.Payload) throws {
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SignalingMessage(payload))) as? [String: Any]
    #expect(json?["protocolVersion"] as? Int == 2)
}

@Test(arguments: [
    SignalingMessage.Payload.registerHost(name: "Mac mini", installationID: "host-1"),
    .registerController(name: "MacBook", installationID: "controller-1"),
    .registerControllerTest(name: "MacBook", installationID: "controller-1"),
])
func registrationCarriesTheOSVersion(payload: SignalingMessage.Payload) throws {
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SignalingMessage(payload))) as? [String: Any]
    let version = ProcessInfo.processInfo.operatingSystemVersionString
    #expect(version.hasPrefix("Version "))
    #expect(json?["osVersion"] as? String == version)
}

@Test func appVersionIsTheBundlesShortVersion() throws {
    let app = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).app")
    defer { try? FileManager.default.removeItem(at: app) }
    let contents = app.appending(path: "Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let info: [String: Any] = [
        "CFBundleIdentifier": "com.dkeepersun.macdesktop.test", "CFBundleShortVersionString": "0.3.1",
        "CFBundleVersion": "42",
    ]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: contents.appending(path: "Info.plist"))
    let bundle = try #require(Bundle(url: app))
    #expect(SignalingMessage.appVersion(of: bundle) == "0.3.1")
}

@Test func otherMessagesCarryNoProtocolVersion() throws {
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
        SignalingMessage(.sessionRequest(hostInstallationID: "host-1"))
    )) as? [String: Any]
    #expect(json?.keys.contains("protocolVersion") == false)
    #expect(json?.keys.contains("appVersion") == false)
    #expect(json?.keys.contains("osVersion") == false)
}

@Test func unknownEndReasonInSessionResumeIsOther() throws {
    let json = #"{"type":"registerHost","name":"mini","installationId":"h","sessionResume":"#
        + #"{"sessionId":"s","peerInstallationId":"c","endReason":"hostScreenLocked"}}"#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    #expect(message.sessionResume?.endReason == .other)
    #expect(SessionState.disconnected(.other).label == "已断开（其他原因）")
}

private func canonicalJSON(_ data: Data) throws -> Data {
    let value = try JSONSerialization.jsonObject(with: data)
    return try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
}

@Test(arguments: [
    "mouseMove", "mouseDown", "mouseDown-middle", "mouseUp", "mouseUp-forward", "keyDown", "keyDown-repeat", "keyDown-macOSAuxiliary",
    "keyUp", "keyUp-macOSVirtual", "releaseAll", "inputEcho", "inputNotExecuted",
    "scroll-trackpad", "scroll-momentum", "scroll-wheel",
])
func sharedInputFixtureRoundTrips(kind: String) throws {
    let file = protocolFixtureRoot.appending(path: "input/\(kind).json")
    let data = try Data(contentsOf: file)
    let message = try JSONDecoder().decode(InputMessage.self, from: data)
    #expect(try canonicalJSON(JSONEncoder().encode(message)) == canonicalJSON(data))
}

@Test func sharedPointerHoverFixtureRoundTrips() throws {
    let file = protocolFixtureRoot.appending(path: "pointer/mouseMove.json")
    let data = try Data(contentsOf: file)
    let message = try JSONDecoder().decode(InputMessage.self, from: data)
    #expect(message == InputMessage(4, hoverAt: CGPoint(x: 0.25, y: 1),
                                    modifierFlags: CGEventFlags(rawValue: 0x20002)))
    #expect(try canonicalJSON(JSONEncoder().encode(message)) == canonicalJSON(data))
}

@Test(arguments: [
    ("hostInputAvailability-missing", false),
    ("hostInputAvailability-recovered", true),
])
func hostInputAvailabilityFixturesRoundTrip(name: String, granted: Bool) throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/\(name).json"))
    var receiver = InputChannelReceiver()
    guard case .hostInputAvailability(let availability)? = receiver.receive(data) else {
        Issue.record("Expected host input availability on the input channel")
        return
    }
    #expect(availability.accessibilityGranted == granted)
    #expect(try canonicalJSON(JSONEncoder().encode(availability)) == canonicalJSON(data))
}

@Test(arguments: [
    #"{"type":"hostInputAvailability"}"#,
    #"{"type":"hostInputAvailability","accessibilityGranted":null}"#,
    #"{"type":"hostInputAvailability","accessibilityGranted":"false"}"#,
    #"{"accessibilityGranted":false}"#,
    #"{"type":"other","accessibilityGranted":false}"#,
])
func inputChannelIgnoresMalformedHostInputAvailability(json: String) {
    var receiver = InputChannelReceiver()
    #expect(receiver.receive(Data(json.utf8)) == nil)
}

@Test(arguments: [("inputEcho", 4, InputMessage.Action.echo), ("inputNotExecuted", 5, .notExecuted)])
func sharedInputResultIsRecognizedByTheInputChannel(kind: String, eventID: UInt64, action: InputMessage.Action) throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/\(kind).json"))
    var receiver = InputChannelReceiver()
    guard case .input(let message)? = receiver.receive(data) else {
        Issue.record("Expected an input result for \(kind)")
        return
    }
    #expect(message == InputMessage(eventID, action))
}

@Test(arguments: [
    #"{"type":"mouseMove","eventID":1,"x":0,"y":1.01}"#,
    #"{"type":"mouseMove","eventID":1,"modifierFlags":-1,"x":0,"y":1}"#,
    #"{"type":"mouseMove","eventID":1,"modifierFlags":9223372036854775808,"x":0,"y":1}"#,
    #"{"type":"keyDown","eventID":1,"modifierFlags":0,"code":"KeyA"}"#,
    #"{"type":"mouseDown","eventID":2,"button":"button6","clickCount":1,"x":0,"y":0}"#,
    #"{"type":"mouseUp","eventID":3,"button":"left","clickCount":0,"x":0,"y":0}"#,
    #"{"type":"inputEcho","eventID":-1}"#,
    #"{"type":"inputNotExecuted","eventID":-1}"#,
    #"{"type":"inputNotExecuted"}"#,
    #"{"type":"scroll","eventID":1,"deltaX":0}"#,
    #"{"type":"scroll","eventID":1,"deltaX":0,"deltaY":1,"momentumPhase":-1}"#,
    #"{"type":"scroll","eventID":1,"deltaX":0,"deltaY":1,"x":0.5}"#,
    #"{"type":"scroll","eventID":1,"deltaX":0,"deltaY":1,"x":0,"y":1.01}"#,
    #"{"type":"keyDown","eventID":1}"#,
    #"{"type":"keyUp","eventID":1,"code":""}"#,
    #"{"type":"keyDown","eventID":1,"code":"KeyA","repeat":"yes"}"#,
    #"{"type":"keyDown","eventID":1,"code":"KeyA","macOSKey":{"kind":"virtual","value":5}}"#,
    #"{"type":"keyUp","eventID":1,"code":"Unidentified","macOSKey":{"kind":"other","value":5}}"#,
    #"{"type":"keyUp","eventID":1,"code":"Unidentified","macOSKey":{"kind":"virtual","value":65536}}"#,
])
func rejectsMalformedInput(json: String) {
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(InputMessage.self, from: Data(json.utf8))
    }
}

@Test func mouseButtonsUseTheAppKitAndQuartzButtonNumbers() {
    #expect(MouseButton.allCases.map(\.buttonNumber) == [0, 1, 2, 3, 4])
    #expect((0...4).compactMap(MouseButton.init(buttonNumber:)) == MouseButton.allCases)
    #expect(MouseButton(buttonNumber: 5) == nil)
    #expect(MouseButton(buttonNumber: -1) == nil)
}

/// A host that does not know a button cannot decode its messages. The input channel drops them
/// without failing, so the session and the input after them keep working.
@Test func inputChannelDropsAButtonItDoesNotKnowAndKeepsReading() throws {
    var receiver = InputChannelReceiver()
    let unknown = Data(#"{"type":"mouseDown","eventID":7,"button":"button6","clickCount":1,"x":0.5,"y":0.5}"#.utf8)
    #expect(receiver.receive(unknown) == nil)
    let next = Data(#"{"type":"mouseUp","eventID":8,"button":"left","clickCount":1,"x":0.5,"y":0.5}"#.utf8)
    guard case .input(let message)? = receiver.receive(next) else {
        Issue.record("Expected the following input to decode")
        return
    }
    #expect(message == InputMessage(8, .up(.left, 1, CGPoint(x: 0.5, y: 0.5))))
}

@Test func cursorFixturesRoundTrip() throws {
    let directory = protocolFixtureRoot.appending(path: "input")
    for name in ["cursor-image", "cursor-reference", "cursor-part"] {
        let input = try Data(contentsOf: directory.appending(path: name + ".json"))
        let output: Data
        if name == "cursor-part" {
            output = try JSONEncoder().encode(JSONDecoder().decode(CursorShapePart.self, from: input))
        } else {
            let message = try JSONDecoder().decode(CursorShape.self, from: input)
            #expect((message.image != nil) == (name == "cursor-image"))
            output = try JSONEncoder().encode(message)
        }
        #expect(try canonicalJSON(input) == canonicalJSON(output))
    }
}

@Test(arguments: [
    ("hostVideoDiagnostics", 6.0 as Double?, VideoNetworkInterface.wifi,
     VideoEncoderAcceleration.hardware as VideoEncoderAcceleration?),
    ("hostVideoDiagnostics-no-encoded-frames", nil, .ethernet, nil),
])
func hostVideoDiagnosticsFixtureRoundTripsThroughTheInputChannel(
    name: String, encodeMilliseconds: Double?, networkInterface: VideoNetworkInterface,
    encoderAcceleration: VideoEncoderAcceleration?
) throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/\(name).json"))
    var receiver = InputChannelReceiver()
    guard case .hostVideoDiagnostics(let sample)? = receiver.receive(data) else {
        Issue.record("Expected host video diagnostics on the existing input channel")
        return
    }
    #expect(sample.encodeMilliseconds == encodeMilliseconds)
    #expect(sample.networkInterface == networkInterface)
    #expect(sample.encoderAcceleration == encoderAcceleration)
    #expect(try canonicalJSON(JSONEncoder().encode(sample)) == canonicalJSON(data))
}

@Test(arguments: [
    #"{"type":"hostVideoDiagnostics","encodeMilliseconds":1}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"encodeMilliseconds":-1}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cpu":-1}}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cpu":null}}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationReason":""}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"qualityLimitationDurationsSeconds":{"cp\u202eu":1}}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"encoderImplementation":"unsafe\nline"}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"networkInterface":"cellular"}"#,
    #"{"type":"hostVideoDiagnostics","idleFrames":0,"encoderAcceleration":"unsupported"}"#,
])
func inputChannelRejectsMalformedHostVideoDiagnostics(_ json: String) {
    var receiver = InputChannelReceiver()
    #expect(receiver.receive(Data(json.utf8)) == nil)
    guard case .input(let echo)? = receiver.receive(Data(#"{"type":"inputEcho","eventID":1}"#.utf8)) else {
        Issue.record("Diagnostics must not affect input echoes")
        return
    }
    #expect(echo == InputMessage(1, .echo))
}

@Test func hostThumbnailFixturesCarryTheJPEGAndItsCaptureTime() throws {
    func decode(_ name: String) throws -> SignalingMessage.Payload {
        let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/\(name)"))
        return try JSONDecoder().decode(SignalingMessage.self, from: data).payload
    }
    guard case let .hostThumbnail(report) = try decode("host-thumbnail.json"), case let .image(thumbnail) = report.update
    else {
        Issue.record("host-thumbnail.json is not a thumbnail")
        return
    }
    #expect(report.showToShareCodeUsers)
    #expect(thumbnail.jpeg.starts(with: [0xFF, 0xD8, 0xFF]))
    #expect(thumbnail.capturedAt == Date(timeIntervalSince1970: 1_796_025_600))
    #expect((thumbnail.width, thumbnail.height) == (320, 200))
    #expect(try decode("host-thumbnail-cleared.json") == .hostThumbnail(HostThumbnailReport(.cleared, showToShareCodeUsers: false)))
    #expect(try decode("host-thumbnail-share-code-users.json") == .hostThumbnail(HostThumbnailReport(nil, showToShareCodeUsers: true)))
    #expect(try decode("host-thumbnails.json") == .hostThumbnails([
        HostThumbnailNotice(hostInstallationID: "host-1", update: .image(thumbnail)),
        HostThumbnailNotice(hostInstallationID: "host-2", update: .cleared),
    ]))
}

@Test func controllersSkipAThumbnailTheyCannotRead() throws {
    let json = """
    {"type": "hostThumbnails", "thumbnails": [
      {"hostInstallationId": "host-1", "imageBase64": "not base64!", "capturedAt": "2026-11-30T08:00:00Z", "width": 320, "height": 200},
      {"hostInstallationId": "host-2", "imageBase64": "/9j/", "capturedAt": "yesterday", "width": 320, "height": 200},
      {"hostInstallationId": "host-3", "imageBase64": "/9j/", "capturedAt": "2026-11-30T08:00:00.250Z", "width": 320, "height": 200},
      {"hostInstallationId": "host-4", "cleared": true}
    ]}
    """
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    let picture = HostThumbnail(jpeg: Data([0xFF, 0xD8, 0xFF]), capturedAt: Date(timeIntervalSince1970: 1_796_025_600.25),
                                width: 320, height: 200)
    #expect(message.payload == .hostThumbnails([
        HostThumbnailNotice(hostInstallationID: "host-3", update: .image(picture)),
        HostThumbnailNotice(hostInstallationID: "host-4", update: .cleared),
    ]))
}
