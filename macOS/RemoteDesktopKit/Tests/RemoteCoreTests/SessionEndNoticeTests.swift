import Foundation
@testable import RemoteCore
import Testing

@Test func sessionEndFixtureRoundTripsThroughTheInputChannel() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/sessionEnd.json"))
    var receiver = InputChannelReceiver()
    guard case .sessionEnd? = receiver.receive(data) else {
        Issue.record("Expected a session end on the input channel")
        return
    }
    let encoded = try JSONEncoder().encode(SessionEndNotice())
    #expect(try JSONSerialization.jsonObject(with: encoded) as? [String: String] == ["type": "sessionEnd"])
    // A host that predates the notice tries these decoders on input-channel frames and drops the rest.
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(InputMessage.self, from: data) }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(SessionVideoRequest.self, from: data) }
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
