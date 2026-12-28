import Foundation
import RemoteCore
import Testing

@Test(arguments: [("active", true), ("cleared", false)])
func hostGoServiceWarningFixturesRoundTrip(suffix: String, active: Bool) throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/hostGoServiceWarning-\(suffix).json"))
    var receiver = InputChannelReceiver()
    guard case .hostGoServiceWarning(let warning)? = receiver.receive(data) else {
        Issue.record("Expected a Go service warning on the input channel")
        return
    }
    #expect(warning.active == active)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let original = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
    #expect(try encoder.encode(warning) == original)
}

@Test(arguments: [
    #"{"type":"hostGoServiceWarning"}"#,
    #"{"type":"hostGoServiceWarning","active":null}"#,
    #"{"type":"hostGoServiceWarning","active":"true"}"#,
    #"{"type":"unknown","active":true}"#,
])
func inputChannelIgnoresMalformedHostGoServiceWarning(json: String) {
    var receiver = InputChannelReceiver()
    #expect(receiver.receive(Data(json.utf8)) == nil)
}
