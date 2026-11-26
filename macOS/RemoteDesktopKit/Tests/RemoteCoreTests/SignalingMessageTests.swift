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

@Test func cursorFixturesRoundTrip() throws {
    let directory = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
        path.deletingLastPathComponent()
    }.appending(path: "protocol/input")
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

@Test func largeCursorAndSubsequentArrowCrossTheSameOrderedChannel() throws {
    let large = CursorShape(hash: "large", hotSpotX: 12, hotSpotY: 30, image: Data(repeating: 255, count: 265_527))
    let arrow = CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: Data([1, 2]))
    var receiver = CursorShapeReceiver()
    var received: [CursorShape] = []
    var sizes: [Int] = []
    for shape in [large, arrow] {
        #expect(shape.send { data in
            sizes.append(data.count)
            if let message = receiver.receive(data) { received.append(message) }
            return data.count <= 262_144
        })
    }
    #expect(sizes.count > 2)
    #expect(sizes.allSatisfy { $0 <= 262_144 })
    #expect(received == [large, arrow])
}
