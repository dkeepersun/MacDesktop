import Foundation

public enum MouseButton: String, Codable, Sendable { case left, right }

public struct InputMessage: Codable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case move(CGPoint)
        case down(MouseButton, Int, CGPoint)
        case up(MouseButton, Int, CGPoint)
        case keyDown(String, repeatKey: Bool? = nil)
        case keyUp(String)
        case releaseAll
        case echo
    }

    public let eventID: UInt64
    public let action: Action

    public init(_ eventID: UInt64, _ action: Action) {
        self.eventID = eventID
        self.action = action
    }

    private enum Field: String, CodingKey { case eventID, type, button, clickCount, x, y, code, `repeat` }
    private enum Kind: String, Codable { case mouseDown, mouseMove, mouseUp, keyDown, keyUp, inputEcho, releaseAll }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let kind = try fields.decode(Kind.self, forKey: .type)
        eventID = try fields.decode(UInt64.self, forKey: .eventID)
        func coordinate(_ key: Field) throws -> CGFloat {
            let value = try fields.decode(CGFloat.self, forKey: key)
            guard (0...1).contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Expected a coordinate in 0...1")
            }
            return value
        }
        switch kind {
        case .inputEcho: action = .echo
        case .releaseAll: action = .releaseAll
        case .keyDown, .keyUp:
            let code = try fields.decode(String.self, forKey: .code)
            guard !code.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .code, in: fields, debugDescription: "Expected a physical key code")
            }
            action = kind == .keyDown
                ? .keyDown(code, repeatKey: try fields.decodeIfPresent(Bool.self, forKey: .repeat))
                : .keyUp(code)
        case .mouseDown, .mouseUp, .mouseMove:
            let point = try CGPoint(x: coordinate(.x), y: coordinate(.y))
            if kind == .mouseMove {
                action = .move(point)
                return
            }
            let button = try fields.decode(MouseButton.self, forKey: .button)
            let count = try fields.decode(Int.self, forKey: .clickCount)
            guard count > 0 else {
                throw DecodingError.dataCorruptedError(forKey: .clickCount, in: fields, debugDescription: "Expected a positive click count")
            }
            action = kind == .mouseDown ? .down(button, count, point) : .up(button, count, point)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(eventID, forKey: .eventID)
        func position(_ point: CGPoint) throws {
            try fields.encode(point.x, forKey: .x)
            try fields.encode(point.y, forKey: .y)
        }
        let kind: Kind
        switch action {
        case .move(let point):
            kind = .mouseMove
            try position(point)
        case let .down(button, count, point), let .up(button, count, point):
            if case .down = action { kind = .mouseDown } else { kind = .mouseUp }
            try position(point)
            try fields.encode(button, forKey: .button)
            try fields.encode(count, forKey: .clickCount)
        case .echo: kind = .inputEcho
        case .releaseAll: kind = .releaseAll
        case let .keyDown(code, repeatKey):
            kind = .keyDown
            try fields.encode(code, forKey: .code)
            try fields.encodeIfPresent(repeatKey, forKey: .repeat)
        case .keyUp(let code):
            kind = .keyUp
            try fields.encode(code, forKey: .code)
        }
        try fields.encode(kind, forKey: .type)
    }
}
