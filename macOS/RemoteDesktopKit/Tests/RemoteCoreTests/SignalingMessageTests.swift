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

@Test func sharedCursorFixturesRoundTrip() throws {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
    for name in ["cursor-image", "cursor-reference"] {
        let input = try Data(contentsOf: repository.appending(path: "protocol/input/\(name).json"))
        let shape = try JSONDecoder().decode(CursorShape.self, from: input)
        #expect((shape.image != nil) == (name == "cursor-image"))
        #expect(try canonicalJSON(input) == canonicalJSON(JSONEncoder().encode(shape)))
    }
}
