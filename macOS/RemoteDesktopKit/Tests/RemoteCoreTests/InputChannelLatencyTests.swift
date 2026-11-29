import Foundation
import RemoteCore
import Testing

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
