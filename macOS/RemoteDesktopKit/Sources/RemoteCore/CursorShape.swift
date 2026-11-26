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

    package func send(_ write: (Data) -> Bool) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let message = try? encoder.encode(self), message.count <= CursorShapePart.maxTotal else { return false }
        if message.count <= CursorShapePart.maxFrame { return write(message) }

        for start in stride(from: 0, to: message.count, by: 32_768) {
            let end = min(start + 32_768, message.count)
            let part = CursorShapePart(offset: start, total: message.count, payload: message.subdata(in: start..<end))
            guard let frame = try? encoder.encode(part), frame.count <= CursorShapePart.maxFrame, write(frame)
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
            buffer = Data()
            total = 0
            return try? decoder.decode(CursorShape.self, from: frame)
        }
        if part.offset == 0 {
            buffer = Data()
            total = part.total
        }
        guard part.total == total, total <= CursorShapePart.maxTotal, part.offset == buffer.count,
              !part.payload.isEmpty, total >= buffer.count + part.payload.count else {
            buffer = Data()
            total = 0
            return nil
        }
        buffer.append(part.payload)
        guard buffer.count == total else { return nil }
        defer { buffer = Data(); total = 0 }
        return try? decoder.decode(CursorShape.self, from: buffer)
    }
}
