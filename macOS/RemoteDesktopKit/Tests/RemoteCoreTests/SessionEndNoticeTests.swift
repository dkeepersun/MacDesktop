import Foundation
@testable import RemoteCore
import Testing

@Test func sessionEndFixtureRoundTripsThroughTheInputChannel() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/sessionEnd.json"))
    var receiver = InputChannelReceiver()
    guard case .sessionEnd(let notice)? = receiver.receive(data) else {
        Issue.record("Expected a session end on the input channel")
        return
    }
    #expect(notice.reason == nil)
    let encoded = try JSONEncoder().encode(SessionEndNotice())
    #expect(try JSONSerialization.jsonObject(with: encoded) as? [String: String] == ["type": "sessionEnd"])
    // The other input-channel decoders reject it, so nothing mistakes it for another message.
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(InputMessage.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(SessionVideoRequest.self, from: data) }
}

@Test func hostSessionEndFixtureCarriesTheReasonAndOtherDecodersRejectIt() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/sessionEnd-host.json"))
    var receiver = InputChannelReceiver()
    guard case .sessionEnd(let notice)? = receiver.receive(data) else {
        Issue.record("Expected a session end on the input channel")
        return
    }
    #expect(notice.reason == .hostDisconnected)
    let encoded = try JSONEncoder().encode(SessionEndNotice(reason: .hostDisconnected))
    #expect(try JSONSerialization.jsonObject(with: encoded) as? [String: String]
        == ["type": "sessionEnd", "reason": "hostDisconnected"])
    #expect(encoded.count <= SessionEndNotice.maxFrameBytes)
    // The other input-channel decoders reject it, so nothing mistakes it for another message.
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(InputMessage.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(HostVideoDiagnostics.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(SessionVideoRequest.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(HostCaptureStatus.self, from: data) }
    var cursor = CursorShapeReceiver()
    #expect(cursor.receive(data) == nil)
}

@Test(arguments: [
    ("sessionEnd-host-updating", DisconnectReason.hostUpdating),
    ("sessionEnd-host-go-service-timeout", DisconnectReason.hostGoServiceTimeout),
])
func hostSessionEndFixturesCarryTheirReason(name: String, reason: DisconnectReason) throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/\(name).json"))
    var receiver = InputChannelReceiver()
    guard case .sessionEnd(let notice)? = receiver.receive(data) else {
        Issue.record("Expected a session end on the input channel")
        return
    }
    #expect(notice.reason == reason)
    let encoded = try JSONEncoder().encode(SessionEndNotice(reason: reason))
    #expect(try JSONSerialization.jsonObject(with: encoded) as? [String: String]
        == ["type": "sessionEnd", "reason": reason.rawValue])
    #expect(encoded.count <= SessionEndNotice.maxFrameBytes)
}

@Test(arguments: [
    #"{"type":"sessionEnded"}"#,
    #"{"type":"sessionVideo","priority":"quality","paused":false}"#,
    #"{"sessionEnd":true}"#,
])
func inputChannelRecognizesOnlyTheSessionEndType(json: String) {
    var receiver = InputChannelReceiver()
    if case .sessionEnd? = receiver.receive(Data(json.utf8)) {
        Issue.record("Accepted \(json)")
    }
}
