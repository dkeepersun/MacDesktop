import Foundation
import RemoteCore
import Testing

@Test func sharedSignalingFixturesRoundTrip() throws {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }
    let directory = repository.appending(path: "protocol/signaling", directoryHint: .isDirectory)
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

private func canonicalJSON(_ data: Data) throws -> Data {
    let value = try JSONSerialization.jsonObject(with: data)
    return try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
}

@Test func sharedInputFixturesRoundTrip() throws {
    let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
    for kind in ["mouseMove", "mouseDown", "mouseUp", "releaseAll", "inputEcho"] {
        let data = try Data(contentsOf: root.appending(path: "protocol/input/\(kind).json"))
        let message = try JSONDecoder().decode(InputMessage.self, from: data)
        #expect(try canonicalJSON(JSONEncoder().encode(message)) == canonicalJSON(data))
    }
}

@Test func inputRejectsInvalidCoordinatesAndClickCount() {
    for fields in [#""x":1.01,"y":0,"clickCount":1"#, #""x":0,"y":-0.1,"clickCount":1"#,
                   #""x":0,"y":1,"clickCount":0"#] {
        let data = Data(#"{"type":"mouseDown","eventID":1,"button":"left",\#(fields)}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(InputMessage.self, from: data) }
    }
}
