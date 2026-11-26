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

    public init(kind: Kind, point: CGPoint, clickCount: Int = 0) {
        self.kind = kind
        self.point = point
        self.clickCount = clickCount
    }
}

@MainActor public final class QuartzMouseInjector {
    private var requestedAccess = false

    public init() {}

    public func post(_ input: PostedMouseEvent) -> Bool {
        if !CGPreflightPostEventAccess() {
            guard !requestedAccess else { return false }
            requestedAccess = true
            guard CGRequestPostEventAccess() else { return false }
        }
        let (type, button): (CGEventType, CGMouseButton) = switch input.kind {
        case .move: (.mouseMoved, .left)
        case .down(.left): (.leftMouseDown, .left)
        case .down(.right): (.rightMouseDown, .right)
        case .up(.left): (.leftMouseUp, .left)
        case .up(.right): (.rightMouseUp, .right)
        case .drag(.left): (.leftMouseDragged, .left)
        case .drag(.right): (.rightMouseDragged, .right)
        }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: input.point, mouseButton: button) else { return false }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(input.clickCount))
        event.post(tap: .cghidEventTap)
        return true
    }
}
