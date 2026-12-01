import Foundation
import RemoteCore
import Testing

@Test func hostInputTimingFixtureRoundTripsThroughTheInputChannel() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "input/hostVideoDiagnostics-input-timing.json"))
    var receiver = InputChannelReceiver()
    guard case .hostVideoDiagnostics(let sample)? = receiver.receive(data) else {
        Issue.record("Expected host diagnostics with input timing on the input channel")
        return
    }
    #expect(sample.inputTiming == HostInputTiming(echoes: 42, queueMilliseconds: 0.35, injectMilliseconds: 0.12,
                                                  echoMilliseconds: 0.08, maximumMilliseconds: 4.5))
    #expect(sample.diagnosticLines.last == "主机输入回显：42 次，排队 0.35 ms，注入 0.12 ms，发送回显 0.08 ms，最长 4.5 ms")
    #expect(try sortedJSON(JSONEncoder().encode(sample)) == sortedJSON(data))
    for invalid in [#"{"echoes":0,"injectMilliseconds":1,"echoMilliseconds":1,"maximumMilliseconds":1}"#,
                    #"{"echoes":1,"injectMilliseconds":-1,"echoMilliseconds":1,"maximumMilliseconds":1}"#] {
        let frame = Data(#"{"type":"hostVideoDiagnostics","idleFrames":0,"inputTiming":\#(invalid)}"#.utf8)
        var receiver = InputChannelReceiver()
        if case .hostVideoDiagnostics? = receiver.receive(frame) { Issue.record("Accepted \(invalid)") }
    }
}

private func sortedJSON(_ data: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
}

@Test(.timeLimit(.minutes(1))) @MainActor func cursorPartsWaitForAnIdleInputChannel() async throws {
    // Far larger than any compressed system cursor, so the image needs many parts.
    let image = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7919) })
    let shape = CursorShape(hash: "large", hotSpotX: 4, hotSpotY: 9, image: image)
    var buffered = 0
    var queuedAheadOfWrites: [Int] = []
    var frames: [Data] = []
    var receiver = CursorShapeReceiver()
    var received: CursorShape?

    let sent = await shape.send(bufferedAmount: {
        // Each poll stands for the link draining part of the queue.
        buffered = max(0, buffered - 16_384)
        return UInt64(buffered)
    }, write: { frame in
        queuedAheadOfWrites.append(buffered)
        buffered += frame.count
        frames.append(frame)
        if let shape = receiver.receive(frame) { received = shape }
        return true
    })

    #expect(sent)
    #expect(received == shape)
    #expect(frames.count > 1)
    // An input echo written after any cursor write waits behind at most one part.
    #expect(queuedAheadOfWrites.allSatisfy { $0 <= 1_024 })
    #expect(frames.allSatisfy { $0.count <= 24 * 1_024 })
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputArrivingDuringACursorTransferWaitsForAtMostTwoParts() async throws {
    // A channel that drains as fast as it is written, as on loopback or a fast link, never makes the transfer wait.
    // Input still shares the main actor with it (DKS-582).
    let shape = CursorShape(hash: "large", hotSpotX: 4, hotSpotY: 9,
                            image: Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7919) }))
    var written = 0
    var writtenWhenInputRan: Int?

    let sent = await shape.send(bufferedAmount: { 0 }, write: { _ in
        written += 1
        if written == 1 {
            // WebRTC delivers the input on the main queue, and the host injects it in a main-actor task.
            DispatchQueue.main.async { Task { @MainActor in writtenWhenInputRan = written } }
        }
        return true
    })

    #expect(sent)
    #expect(written > 20)
    // Without its turn the input runs only once the whole transfer is done.
    #expect((writtenWhenInputRan ?? .max) <= 2, "input ran after part \(writtenWhenInputRan.map(String.init) ?? "none") of \(written)")
}
