import CoreGraphics
import RemoteCore

public struct PostedMouseEvent: Equatable {
    public let type: CGEventType
    public let point: CGPoint
    public let button: MouseButton
    public let clickCount: Int

    public init(type: CGEventType, point: CGPoint, button: MouseButton, clickCount: Int) {
        self.type = type
        self.point = point
        self.button = button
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
        guard let event = CGEvent(mouseEventSource: nil, mouseType: input.type,
                                  mouseCursorPosition: input.point,
                                  mouseButton: input.button == .left ? .left : .right) else { return false }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(input.clickCount))
        event.post(tap: .cghidEventTap)
        return true
    }
}
