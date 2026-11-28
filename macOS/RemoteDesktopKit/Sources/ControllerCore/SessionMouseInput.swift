import AppKit
import OSLog
import RemoteCore

@MainActor public final class SessionMouseInput {
    public enum Focus {
        case focused, windowNotKey, applicationInactive
    }

    private enum ForwardingState: String {
        case noPicture, windowNotKey, applicationInactive, enabled
    }

    private let controller: ControllerSessionEngine
    private let frameAspectRatio: () -> CGFloat?
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "input")
    private var lastState: ForwardingState?
    // A new contact can be prepared while the previous gesture still has momentum.
    private var preparedScrollPansLocally: Bool?
    private var pansCurrentScroll = false

    public init(controller: ControllerSessionEngine, frameAspectRatio: @escaping () -> CGFloat?) {
        self.controller = controller
        self.frameAspectRatio = frameAspectRatio
    }

    public func updateFocus(_ focus: Focus) {
        controller.setSessionWindowFocused(focus == .focused)
        _ = updateForwardingState(focus, hasPicture: frameAspectRatio() != nil)
    }

    public func stop() {
        controller.setSessionWindowFocused(false)
        lastState = nil
        preparedScrollPansLocally = nil
        pansCurrentScroll = false
    }

    public func scrollWheel(
        _ event: NSEvent, at position: CGPoint, in bounds: CGRect, focus: Focus,
        blocksForwarding: Bool, allowsLocalPan: Bool, panLocally: (NSEvent) -> Void
    ) {
        guard case let .scroll(scroll)? = ControllerMouseEvent(scrollWheel: event) else { return }
        if shouldPanLocally(scroll, requested: allowsLocalPan && event.modifierFlags.contains(.option)) {
            panLocally(event)
        } else {
            forward(.scroll(scroll), at: position, in: bounds, focus: focus, blocksForwarding: blocksForwarding)
        }
    }

    private func shouldPanLocally(_ scroll: ScrollInput, requested: Bool) -> Bool {
        if let momentum = scroll.momentumPhase {
            let pansLocally = pansCurrentScroll
            if momentum == CGMomentumScrollPhase.end.rawValue { pansCurrentScroll = false }
            return pansLocally
        }
        guard let phase = scroll.scrollPhase else { return requested }
        if phase == CGScrollPhase.mayBegin.rawValue {
            let pansLocally = preparedScrollPansLocally ?? requested
            preparedScrollPansLocally = pansLocally
            return pansLocally
        }
        let cancelled = phase == CGScrollPhase.cancelled.rawValue
        if let prepared = preparedScrollPansLocally {
            preparedScrollPansLocally = nil
            if cancelled { return prepared }
            pansCurrentScroll = prepared
        } else if phase == CGScrollPhase.began.rawValue {
            pansCurrentScroll = requested
        }
        let pansLocally = pansCurrentScroll
        if cancelled { pansCurrentScroll = false }
        return pansLocally
    }

    /// Returns whether the picture and focus checks admitted the event.
    @discardableResult public func forward(
        _ event: ControllerMouseEvent, at position: CGPoint, in bounds: CGRect, focus: Focus,
        blocksForwarding: Bool = false
    ) -> Bool {
        let aspectRatio = frameAspectRatio()
        guard updateForwardingState(focus, hasPicture: aspectRatio != nil) == .enabled, let aspectRatio else { return false }
        // Metal fits the picture inside the native bounds while SwiftUI updates the view size.
        let picture = ControllerSessionEngine.pictureRect(in: bounds.size, aspectRatio: aspectRatio)
            .offsetBy(dx: bounds.minX, dy: bounds.minY)
        controller.mouse(event, at: position, in: picture, blocksForwarding: blocksForwarding)
        return true
    }

    private func updateForwardingState(_ focus: Focus, hasPicture: Bool) -> ForwardingState {
        let state: ForwardingState
        if !hasPicture {
            state = .noPicture
        } else {
            state = switch focus {
            case .focused: .enabled
            case .windowNotKey: .windowNotKey
            case .applicationInactive: .applicationInactive
            }
        }
        guard lastState != state else { return state }
        lastState = state
        if state == .enabled {
            logger.notice("Mouse forwarding enabled")
        } else {
            logger.notice("Mouse forwarding blocked: \(state.rawValue, privacy: .public)")
        }
        return state
    }
}
