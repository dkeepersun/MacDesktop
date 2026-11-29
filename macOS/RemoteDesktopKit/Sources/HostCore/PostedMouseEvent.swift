import Carbon
import CoreGraphics
import RemoteCore

public struct PostedMouseEvent: Equatable {
    public enum Kind: Equatable {
        case move
        case down(MouseButton)
        case up(MouseButton)
        case drag(MouseButton)
    }

    public let kind: Kind
    public let point: CGPoint
    public let clickCount: Int
    public let flags: CGEventFlags

    public init(kind: Kind, point: CGPoint, clickCount: Int = 0, flags: CGEventFlags = []) {
        self.kind = kind
        self.point = point
        self.clickCount = clickCount
        self.flags = flags
    }
}

public struct PostedScrollEvent {
    public let unit = CGScrollEventUnit.pixel
    public let deltaX: Int32
    public let deltaY: Int32
    public let scrollPhase: UInt32?
    public let momentumPhase: UInt32?
    public let location: CGPoint?
    public let flags: CGEventFlags
}

public struct PostedKeyEvent {
    public let code: String
    public let virtualKey: CGKeyCode?
    package let auxiliaryKey: UInt16?
    public let isDown: Bool
    public let isRepeat: Bool
    public let flags: CGEventFlags
}

public typealias QuartzMouseInjector = QuartzInputInjector

@MainActor public final class QuartzInputInjector {
    private var requestedAccess = false
    private var capsLock: (hardware: Bool, enabled: Bool)?

    public init() {}

    private func canPost() -> Bool {
        if CGPreflightPostEventAccess() { return true }
        guard !requestedAccess else { return false }
        requestedAccess = true
        return CGRequestPostEventAccess()
    }

    public func post(_ input: PostedMouseEvent) -> Bool {
        guard canPost(), let event = Self.makeEvent(input) else { return false }
        event.post(tap: .cghidEventTap)
        return true
    }

    /// The Quartz event for a mouse input. Buttons past the right one become `otherMouse` events
    /// carrying their button number, which is how apps tell the middle and side buttons apart.
    nonisolated package static func makeEvent(_ input: PostedMouseEvent) -> CGEvent? {
        let (type, button): (CGEventType, MouseButton) = switch input.kind {
        case .move: (.mouseMoved, .left)
        case .down(let button):
            (button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown, button)
        case .up(let button):
            (button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp, button)
        case .drag(let button):
            (button == .left ? .leftMouseDragged : button == .right ? .rightMouseDragged : .otherMouseDragged, button)
        }
        guard let quartzButton = CGMouseButton(rawValue: UInt32(button.buttonNumber)),
              let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: input.point, mouseButton: quartzButton) else { return nil }
        event.flags = event.flags.subtracting(KeyboardModifier.allFlags).union(input.flags)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.buttonNumber))
        event.setIntegerValueField(.mouseEventClickState, value: Int64(input.clickCount))
        return event
    }

    func post(_ input: PostedScrollEvent) -> Bool {
        guard canPost(),
              let event = CGEvent(scrollWheelEvent2Source: nil, units: input.unit, wheelCount: 2,
                                  wheel1: input.deltaY, wheel2: input.deltaX, wheel3: 0) else { return false }
        if let location = input.location { event.location = location }
        event.flags = event.flags.subtracting(KeyboardModifier.allFlags).union(input.flags)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(input.scrollPhase ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(input.momentumPhase ?? 0))
        event.post(tap: .cghidEventTap)
        return true
    }

    func post(_ input: PostedKeyEvent) -> Bool {
        guard canPost() else { return false }
        if let keyType = input.auxiliaryKey {
            guard let event = KeyboardMediaEvent.makeEvent(keyType: keyType, isDown: input.isDown,
                                                            isRepeat: input.isRepeat, flags: input.flags) else { return false }
            event.post(tap: .cghidEventTap)
            return true
        }
        guard let virtualKey = input.virtualKey else { return false }
        let isoKeyboard = KeyboardCode.isISO(keyboardType: Int64(LMGetKbdType()))
        let key = KeyboardCode.adjusted(virtualKey, isoKeyboard: isoKeyboard)
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: input.isDown) else { return false }

        let isCapsLock = key == CGKeyCode(kVK_CapsLock)
        if isCapsLock || KeyboardModifier.matching(key) != nil { event.type = .flagsChanged }
        var flags = event.flags.intersection([.maskNumericPad, .maskNonCoalesced]).union(input.flags)
        if capsLockEnabled(for: event, toggling: isCapsLock && input.isDown && !input.isRepeat) {
            flags.insert(.maskAlphaShift)
        }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: input.isRepeat ? 1 : 0)
        event.post(tap: .cghidEventTap)
        return true
    }

    private func capsLockEnabled(for event: CGEvent, toggling: Bool) -> Bool {
        guard toggling || capsLock != nil else { return event.flags.contains(.maskAlphaShift) }
        let hardware = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        // Keep consecutive injected events consistent while honoring local changes on the host.
        if capsLock?.hardware != hardware { capsLock = nil }
        let enabled = capsLock?.enabled ?? hardware
        if !toggling { return enabled }
        capsLock = (hardware, !enabled)
        return !enabled
    }
}
