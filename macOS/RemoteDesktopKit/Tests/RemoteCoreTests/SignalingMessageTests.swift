import Foundation
import RemoteCore
import Testing

private let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
    path.deletingLastPathComponent()
}

@Test func sharedSignalingFixturesRoundTrip() throws {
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

@Test func cursorFixturesRoundTrip() throws {
    let directory = repository.appending(path: "protocol/input")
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
