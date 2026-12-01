import Foundation

public struct CursorShape: Codable, Equatable, Sendable {
    private enum Kind: String, Codable { case cursorShape }
    private var type = Kind.cursorShape
    public let hash: String
    public let hotSpotX: Double
    public let hotSpotY: Double
    public let image: Data?

    public init(hash: String, hotSpotX: Double, hotSpotY: Double, image: Data? = nil) {
        self.hash = hash
        self.hotSpotX = hotSpotX
        self.hotSpotY = hotSpotY
        self.image = image
    }

    @MainActor package func send(bufferedAmount: () -> UInt64?, write: (Data) -> Bool) async -> Bool {
        func sendFrame(_ frame: Data) async -> Bool {
            // Input and echoes share this ordered channel, so they never wait behind more than one cursor frame.
            // They also share the main actor. A channel that drains at once never makes the loop below wait,
            // so give input that arrived meanwhile its turn before every frame (DKS-582).
            await Task.yield()
            while !Task.isCancelled, let buffered = bufferedAmount() {
                if buffered <= CursorShapePart.idleBufferLimit { return write(frame) }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let message = try? encoder.encode(self), message.count <= CursorShapePart.maxTotal else { return false }
        if message.count <= CursorShapePart.payloadSize { return await sendFrame(message) }

        for start in stride(from: 0, to: message.count, by: CursorShapePart.payloadSize) {
            let end = min(start + CursorShapePart.payloadSize, message.count)
            let part = CursorShapePart(offset: start, total: message.count, payload: message.subdata(in: start..<end))
            guard let frame = try? encoder.encode(part), frame.count <= CursorShapePart.maxFrame, await sendFrame(frame)
            else { return false }
        }
        return true
    }
}

// The reliable ordered input channel carries complete JSON messages. Keep every frame
// below SCTP's per-message limit, including JSON and base64 overhead.
package struct CursorShapePart: Codable {
    static let maxFrame = 65_536
    static let maxTotal = 16 * 1024 * 1024
    // About 22 KB per frame after base64, a few milliseconds of Wi-Fi airtime.
    static let payloadSize = 16_384
    static let idleBufferLimit: UInt64 = 1_024
    private enum Kind: String, Codable { case cursorShapePart }
    private var type = Kind.cursorShapePart
    let offset: Int
    let total: Int
    let payload: Data

    init(offset: Int, total: Int, payload: Data) {
        self.offset = offset
        self.total = total
        self.payload = payload
    }
}

package struct CursorShapeReceiver {
    private var buffer = Data()
    private var total = 0

    package init() {}

    package mutating func receive(_ frame: Data) -> CursorShape? {
        let decoder = JSONDecoder()
        guard frame.count <= CursorShapePart.maxFrame else { return nil }
        guard let part = try? decoder.decode(CursorShapePart.self, from: frame) else {
            // Other messages on the shared input channel can arrive between cursor fragments.
            guard let shape = try? decoder.decode(CursorShape.self, from: frame) else { return nil }
            self = Self()
            return shape
        }
        if part.offset == 0 {
            buffer = Data()
            total = part.total
        }
        guard part.total == total, total <= CursorShapePart.maxTotal, part.offset == buffer.count,
              !part.payload.isEmpty, total >= buffer.count + part.payload.count else {
            self = Self()
            return nil
        }
        buffer.append(part.payload)
        guard buffer.count == total else { return nil }
        defer { self = Self() }
        return try? decoder.decode(CursorShape.self, from: buffer)
    }
}
