import Foundation

public enum MouseButton: String, Codable, Sendable { case left, right }

public struct InputMessage: Codable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case move(CGPoint)
        case down(MouseButton, Int, CGPoint)
        case up(MouseButton, Int, CGPoint)
        case releaseAll
        case echo
    }

    public let eventID: UInt64
    public let action: Action

    public init(_ eventID: UInt64, _ action: Action) {
        self.eventID = eventID
        self.action = action
    }

    private enum Keys: String, CodingKey { case type, eventID, x, y, button, clickCount }
    private enum Kind: String, Codable { case mouseMove, mouseDown, mouseUp, releaseAll, inputEcho }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        eventID = try fields.decode(UInt64.self, forKey: .eventID)
        let kind = try fields.decode(Kind.self, forKey: .type)
        switch kind {
        case .inputEcho: action = .echo
        case .releaseAll: action = .releaseAll
        case .mouseMove, .mouseDown, .mouseUp:
            let x = try fields.decode(Double.self, forKey: .x)
            let y = try fields.decode(Double.self, forKey: .y)
            guard (0...1).contains(x), (0...1).contains(y) else {
                throw DecodingError.dataCorruptedError(forKey: .x, in: fields, debugDescription: "Expected normalized coordinates")
            }
            let point = CGPoint(x: x, y: y)
            if kind == .mouseMove { action = .move(point); return }
            let button = try fields.decode(MouseButton.self, forKey: .button)
            let count = try fields.decode(Int.self, forKey: .clickCount)
            guard count > 0 else {
                throw DecodingError.dataCorruptedError(forKey: .clickCount, in: fields, debugDescription: "Expected positive click count")
            }
            action = kind == .mouseDown ? .down(button, count, point) : .up(button, count, point)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(eventID, forKey: .eventID)
        let kind: Kind
        let point: CGPoint?
        switch action {
        case .move(let position):
            kind = .mouseMove
            point = position
        case .down(let button, let count, let position), .up(let button, let count, let position):
            if case .down = action { kind = .mouseDown } else { kind = .mouseUp }
            try fields.encode(button, forKey: .button)
            try fields.encode(count, forKey: .clickCount)
            point = position
        case .releaseAll: kind = .releaseAll; point = nil
        case .echo: kind = .inputEcho; point = nil
        }
        try fields.encode(kind, forKey: .type)
        try fields.encodeIfPresent(point?.x, forKey: .x)
        try fields.encodeIfPresent(point?.y, forKey: .y)
    }
}
