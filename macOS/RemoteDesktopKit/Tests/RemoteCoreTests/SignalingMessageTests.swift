import Foundation
import RemoteCore
import Testing

var fixtureRoot: URL {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }
    return repository.appending(path: "protocol")
}

private func signalingFixtures(at path: String) throws -> [URL] {
    let directory = fixtureRoot.appending(path: path, directoryHint: .isDirectory)
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }
}

@Test func sharedSignalingFixturesRoundTrip() throws {
    var kinds: Set<SignalingMessage.Kind> = []
    for fixture in try signalingFixtures(at: "signaling") {
        let input = try Data(contentsOf: fixture)
        let message = try SignalingMessage.decodeJSON(input)
        let output = try JSONEncoder().encode(message)
        kinds.insert(message.kind)
        #expect(try canonicalJSON(input) == canonicalJSON(output), "\(fixture.lastPathComponent)")
    }
    #expect(kinds == Set(SignalingMessage.Kind.allCases))
}

@Test func sharedSignalingFixturesRejectDuplicateKeys() throws {
    let fixtures = try signalingFixtures(at: "signaling/duplicate-keys")
    try #require(!fixtures.isEmpty)
    for fixture in fixtures {
        let input = try Data(contentsOf: fixture)
        #expect(throws: DecodingError.self, "\(fixture.lastPathComponent)") {
            try SignalingMessage.decodeJSON(input)
        }
    }
}

private func canonicalJSON(_ data: Data) throws -> Data {
    let value = try JSONSerialization.jsonObject(with: data)
    return try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
}

@Test(arguments: [
    "mouseMove", "mouseDown", "mouseUp", "keyDown", "keyDown-repeat", "keyDown-macOSAuxiliary",
    "keyUp", "keyUp-macOSVirtual", "releaseAll", "inputEcho",
    "scroll-trackpad", "scroll-momentum", "scroll-wheel",
])
func sharedInputFixtureRoundTrips(kind: String) throws {
    let file = fixtureRoot.appending(path: "input/\(kind).json")
    let data = try Data(contentsOf: file)
    let message = try JSONDecoder().decode(InputMessage.self, from: data)
    #expect(try canonicalJSON(JSONEncoder().encode(message)) == canonicalJSON(data))
}

@Test(arguments: [
    #"{"type":"mouseMove","eventID":1,"x":0,"y":1.01}"#,
    #"{"type":"mouseDown","eventID":2,"button":"middle","clickCount":1,"x":0,"y":0}"#,
    #"{"type":"mouseUp","eventID":3,"button":"left","clickCount":0,"x":0,"y":0}"#,
    #"{"type":"inputEcho","eventID":-1}"#,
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

@Test func cursorFixturesRoundTrip() throws {
    let directory = fixtureRoot.appending(path: "input")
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
