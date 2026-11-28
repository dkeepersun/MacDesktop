import CoreGraphics
import Foundation

public enum MouseButton: String, Codable, Sendable { case left, right }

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

        package var changesMouseButtons: Bool {
            switch self {
            case .down, .up, .releaseAll: true
            default: false
            }
        }
    }

    public let eventID: UInt64
    public let action: Action
    public let afterButtonEventID: UInt64?
    public let modifierFlags: CGEventFlags?
    public let finalDragModifierFlags: CGEventFlags?

    public init(_ eventID: UInt64, _ action: Action) {
        self.init(eventID, action, afterButtonEventID: nil, modifierFlags: nil, finalDragModifierFlags: nil)
    }

    public init(_ eventID: UInt64, move point: CGPoint, afterButtonEventID: UInt64? = nil,
                modifierFlags: CGEventFlags? = nil) {
        self.init(eventID, .move(point), afterButtonEventID: afterButtonEventID,
                  modifierFlags: modifierFlags, finalDragModifierFlags: nil)
    }

    package init(_ eventID: UInt64, mouseUp button: MouseButton, clickCount: Int, at point: CGPoint,
                 finalDragModifierFlags: CGEventFlags) {
        self.init(eventID, .up(button, clickCount, point), afterButtonEventID: nil,
                  modifierFlags: nil, finalDragModifierFlags: finalDragModifierFlags)
    }

    private init(_ eventID: UInt64, _ action: Action, afterButtonEventID: UInt64?,
                 modifierFlags: CGEventFlags?, finalDragModifierFlags: CGEventFlags?) {
        self.eventID = eventID
        self.action = action
        self.afterButtonEventID = afterButtonEventID
        self.modifierFlags = modifierFlags
        self.finalDragModifierFlags = finalDragModifierFlags
    }

    private enum Field: String, CodingKey {
        case eventID, type, button, clickCount, x, y, code, `repeat`, macOSKey, afterButtonEventID
        case modifierFlags, finalDragModifierFlags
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
        afterButtonEventID = try fields.decodeIfPresent(UInt64.self, forKey: .afterButtonEventID)
        if let afterButtonEventID, kind != .mouseMove || afterButtonEventID == 0 || afterButtonEventID >= eventID {
            throw DecodingError.dataCorruptedError(forKey: .afterButtonEventID, in: fields,
                                                   debugDescription: "Expected an earlier button event ID on a movement")
        }
        func decodeFlags(_ field: Field, for expectedKind: Kind) throws -> CGEventFlags? {
            guard let value = try fields.decodeIfPresent(UInt64.self, forKey: field) else { return nil }
            let flags = CGEventFlags(rawValue: value)
            guard kind == expectedKind, flags.isSubset(of: KeyboardModifier.allFlags) else {
                throw DecodingError.dataCorruptedError(forKey: field, in: fields,
                                                       debugDescription: "Unexpected keyboard modifier flags")
            }
            return flags
        }
        modifierFlags = try decodeFlags(.modifierFlags, for: .mouseMove)
        finalDragModifierFlags = try decodeFlags(.finalDragModifierFlags, for: .mouseUp)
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
            try fields.encodeIfPresent(afterButtonEventID, forKey: .afterButtonEventID)
            try fields.encodeIfPresent(modifierFlags?.rawValue, forKey: .modifierFlags)
        case let .down(button, count, point), let .up(button, count, point):
            try position(point)
            try fields.encode(button, forKey: .button)
            try fields.encode(count, forKey: .clickCount)
            try fields.encodeIfPresent(finalDragModifierFlags?.rawValue, forKey: .finalDragModifierFlags)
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
