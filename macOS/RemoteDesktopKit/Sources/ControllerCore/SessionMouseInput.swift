import AppKit
import OSLog
import RemoteCore

@MainActor public final class SessionMouseInput {
    public enum Focus {
        case focused, windowNotKey, applicationInactive
    }

    private enum ForwardingState: Equatable {
        case blocked(MouseInputDropReason), enabled
    }

    private let controller: ControllerSessionEngine
    private let frameAspectRatio: () -> CGFloat?
    private let logger: Logger
    private let logClickDrop: (String) -> Void
    private var lastState: ForwardingState?
    private var lastClickDrop: MouseInputDropReason?
    // A new contact can be prepared while the previous gesture still has momentum.
    private var preparedScrollPansLocally: Bool?
    private var pansCurrentScroll = false

    public init(
        controller: ControllerSessionEngine, frameAspectRatio: @escaping () -> CGFloat?,
        logClickDrop: ((String) -> Void)? = nil
    ) {
        self.controller = controller
        self.frameAspectRatio = frameAspectRatio
        let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "input")
        self.logger = logger
        self.logClickDrop = logClickDrop ?? { reason in
            logger.notice("Mouse click discarded: \(reason, privacy: .public)")
        }
    }

    public func updateFocus(_ focus: Focus) {
        controller.setSessionWindowFocused(focus == .focused)
        _ = updateForwardingState(focus, hasPicture: frameAspectRatio() != nil)
    }

    public func stop() {
        controller.setSessionWindowFocused(false)
        lastState = nil
        lastClickDrop = nil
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
        blocksForwarding: Bool = false, visibleRect: CGRect? = nil
    ) -> Bool {
        guard let picture = forwardingPicture(for: event, in: bounds, focus: focus) else { return false }
        let reason = controller.receiveMouse(event, at: position, in: picture, visibleRect: visibleRect,
                                             blocksForwarding: blocksForwarding)
        logClickResult(event, drop: reason)
        return true
    }

    /// Also diagnose clicks consumed by AppKit or a local SwiftUI control.
    public func observeClick(
        _ event: ControllerMouseEvent, at position: CGPoint, in bounds: CGRect, focus: Focus,
        blocksForwarding: Bool, visibleRect: CGRect
    ) {
        guard let picture = forwardingPicture(for: event, in: bounds, focus: focus),
              let reason = controller.mouseRejection(event, at: position, in: picture, visibleRect: visibleRect,
                                                     blocksForwarding: blocksForwarding) else { return }
        logClickResult(event, drop: reason)
    }

    private func forwardingPicture(for event: ControllerMouseEvent, in bounds: CGRect, focus: Focus) -> CGRect? {
        let aspectRatio = frameAspectRatio()
        let state = updateForwardingState(focus, hasPicture: aspectRatio != nil)
        if case .blocked(let reason) = state {
            logClickResult(event, drop: reason)
            return nil
        }
        guard let aspectRatio else { return nil }
        // Metal fits the picture inside the native bounds while SwiftUI updates the view size.
        return ControllerSessionEngine.pictureRect(in: bounds.size, aspectRatio: aspectRatio)
            .offsetBy(dx: bounds.minX, dy: bounds.minY)
    }

    private func logClickResult(_ event: ControllerMouseEvent, drop reason: MouseInputDropReason?) {
        switch event {
        case .down, .up:
            guard lastClickDrop != reason else { return }
            lastClickDrop = reason
            if let reason { logClickDrop(reason.rawValue) }
        default:
            break
        }
    }

    private func updateForwardingState(_ focus: Focus, hasPicture: Bool) -> ForwardingState {
        let state: ForwardingState
        if !hasPicture {
            state = .blocked(.noPicture)
        } else {
            state = switch focus {
            case .focused: .enabled
            case .windowNotKey: .blocked(.windowNotKey)
            case .applicationInactive: .blocked(.applicationInactive)
            }
        }
        guard lastState != state else { return state }
        lastState = state
        switch state {
        case .enabled:
            logger.notice("Mouse forwarding enabled")
        case .blocked(let reason):
            logger.notice("Mouse forwarding blocked: \(reason.rawValue, privacy: .public)")
        }
        return state
    }
}
