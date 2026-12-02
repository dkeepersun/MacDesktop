import CoreGraphics
import Foundation

/// A mouse button on the wire. A message with a button the host does not know does not decode and is dropped,
/// so the session keeps working without it.
public enum MouseButton: String, Codable, CaseIterable, Sendable {
    case left, right, middle, back, forward

    /// The AppKit and Quartz button number: 0 left, 1 right, 2 middle, 3 back, 4 forward.
    public var buttonNumber: Int {
        switch self {
        case .left: 0
        case .right: 1
        case .middle: 2
        case .back: 3
        case .forward: 4
        }
    }

    /// The button for an AppKit or Quartz button number, or nil for buttons past the fifth.
    public init?(buttonNumber: Int) {
        guard let button = Self.allCases.first(where: { $0.buttonNumber == buttonNumber }) else { return nil }
        self = button
    }
}

public struct ScrollInput: Equatable, Sendable {
    // Pixel deltas in the direction reported by the controller's OS.
    public let deltaX: Double
    public let deltaY: Double
    // Raw Quartz CGScrollPhase and CGMomentumScrollPhase values, respectively.
    public let scrollPhase: UInt32?
    public let momentumPhase: UInt32?

    public init(deltaX: Double, deltaY: Double, scrollPhase: UInt32? = nil, momentumPhase: UInt32? = nil) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.scrollPhase = scrollPhase
        self.momentumPhase = momentumPhase
    }
}

public struct PhysicalKey: Hashable, Sendable, ExpressibleByStringLiteral {
    public let code: String
    package let macOSKey: MacOSKey?

    public init(_ code: String) {
        self.code = code
        macOSKey = nil
    }

    public init(stringLiteral value: String) { self.init(value) }

    package init(macOSKey: MacOSKey) {
        code = "Unidentified"
        self.macOSKey = macOSKey
    }

    package struct MacOSKey: Codable, Hashable, Sendable {
        package enum Kind: String, Codable, Sendable { case virtual, auxiliary }
        package let kind: Kind
        package let value: UInt16

        package init(_ kind: Kind, _ value: UInt16) {
            self.kind = kind
            self.value = value
        }
    }
}

public struct InputMessage: Codable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case move(CGPoint)
        case down(MouseButton, Int, CGPoint)
        case up(MouseButton, Int, CGPoint)
        case scroll(ScrollInput, at: CGPoint? = nil)
        case keyDown(PhysicalKey, repeatKey: Bool? = nil)
        case keyUp(PhysicalKey)
        case releaseAll
        case echo
        case notExecuted
    }

    public let eventID: UInt64
    public let action: Action
    public let modifierFlags: CGEventFlags?
    /// When the WebRTC thread delivered the message, before it waited for the main thread. Not sent.
    package var receivedAt: ContinuousClock.Instant?

    public init(_ eventID: UInt64, _ action: Action) {
        self.eventID = eventID
        self.action = action
        modifierFlags = nil
    }

    public init(_ eventID: UInt64, hoverAt point: CGPoint, modifierFlags: CGEventFlags) {
        self.eventID = eventID
        action = .move(point)
        self.modifierFlags = modifierFlags
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.eventID == rhs.eventID && lhs.action == rhs.action && lhs.modifierFlags == rhs.modifierFlags
    }

    private enum Field: String, CodingKey {
        case eventID, type, button, clickCount, x, y, code, `repeat`, macOSKey
        case modifierFlags
        case deltaX, deltaY, scrollPhase, momentumPhase
    }
    private enum Kind: String, Codable {
        case mouseDown, mouseMove, mouseUp, scroll, keyDown, keyUp, releaseAll, inputEcho, inputNotExecuted
    }

    // Only the message type is safe to include in diagnostics.
    package var typeName: String { kind.rawValue }

    private var kind: Kind {
        switch action {
        case .down: .mouseDown
        case .move: .mouseMove
        case .up: .mouseUp
        case .scroll: .scroll
        case .keyDown: .keyDown
        case .keyUp: .keyUp
        case .releaseAll: .releaseAll
        case .echo: .inputEcho
        case .notExecuted: .inputNotExecuted
        }
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let kind = try fields.decode(Kind.self, forKey: .type)
        eventID = try fields.decode(UInt64.self, forKey: .eventID)
        modifierFlags = try fields.decodeIfPresent(UInt64.self, forKey: .modifierFlags).map(CGEventFlags.init(rawValue:))
        if let modifierFlags, kind != .mouseMove || !modifierFlags.isSubset(of: KeyboardModifier.allFlags) {
            throw DecodingError.dataCorruptedError(forKey: .modifierFlags, in: fields,
                                                   debugDescription: "Expected keyboard modifier flags on a hover movement")
        }
        func coordinate(_ key: Field) throws -> CGFloat {
            let value = try fields.decode(CGFloat.self, forKey: key)
            guard (0...1).contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Expected a coordinate in 0...1")
            }
            return value
        }
        switch kind {
        case .inputEcho: action = .echo
        case .inputNotExecuted: action = .notExecuted
        case .releaseAll: action = .releaseAll
        case .scroll:
            let scroll = try ScrollInput(
                deltaX: fields.decode(Double.self, forKey: .deltaX),
                deltaY: fields.decode(Double.self, forKey: .deltaY),
                scrollPhase: fields.decodeIfPresent(UInt32.self, forKey: .scrollPhase),
                momentumPhase: fields.decodeIfPresent(UInt32.self, forKey: .momentumPhase)
            )
            let point: CGPoint? = if fields.contains(.x) || fields.contains(.y) {
                try CGPoint(x: coordinate(.x), y: coordinate(.y))
            } else {
                nil
            }
            action = .scroll(scroll, at: point)
        case .keyDown, .keyUp:
            let code = try fields.decode(String.self, forKey: .code)
            guard !code.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .code, in: fields, debugDescription: "Expected a physical key code")
            }
            let native = try fields.decodeIfPresent(PhysicalKey.MacOSKey.self, forKey: .macOSKey)
            guard native == nil || code == "Unidentified" else {
                throw DecodingError.dataCorruptedError(forKey: .macOSKey, in: fields,
                                                       debugDescription: "A macOS key requires an unidentified physical code")
            }
            let key = native.map { PhysicalKey(macOSKey: $0) } ?? PhysicalKey(code)
            action = kind == .keyDown
                ? .keyDown(key, repeatKey: try fields.decodeIfPresent(Bool.self, forKey: .repeat))
                : .keyUp(key)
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
        try fields.encode(kind, forKey: .type)
        func position(_ point: CGPoint) throws {
            try fields.encode(point.x, forKey: .x)
            try fields.encode(point.y, forKey: .y)
        }
        switch action {
        case .move(let point):
            try position(point)
            try fields.encodeIfPresent(modifierFlags?.rawValue, forKey: .modifierFlags)
        case let .down(button, count, point), let .up(button, count, point):
            try position(point)
            try fields.encode(button, forKey: .button)
            try fields.encode(count, forKey: .clickCount)
        case let .scroll(scroll, point):
            try fields.encode(scroll.deltaX, forKey: .deltaX)
            try fields.encode(scroll.deltaY, forKey: .deltaY)
            try fields.encodeIfPresent(scroll.scrollPhase, forKey: .scrollPhase)
            try fields.encodeIfPresent(scroll.momentumPhase, forKey: .momentumPhase)
            if let point { try position(point) }
        case .echo, .notExecuted, .releaseAll:
            break
        case let .keyDown(key, repeatKey):
            try fields.encode(key.code, forKey: .code)
            try fields.encodeIfPresent(key.macOSKey, forKey: .macOSKey)
            try fields.encodeIfPresent(repeatKey, forKey: .repeat)
        case .keyUp(let key):
            try fields.encode(key.code, forKey: .code)
            try fields.encodeIfPresent(key.macOSKey, forKey: .macOSKey)
        }
    }
}
