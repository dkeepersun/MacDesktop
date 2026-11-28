import CoreGraphics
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
    private let video: WebRTCVideo
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "input")
    private var lastState: ForwardingState?
    private var pansCurrentScroll = false

    public init(controller: ControllerSessionEngine, video: WebRTCVideo) {
        self.controller = controller
        self.video = video
    }

    public func updateFocus(_ focus: Focus) {
        controller.setSessionWindowFocused(focus == .focused)
        _ = updateForwardingState(focus, hasPicture: video.frameAspectRatio != nil)
    }

    public func stop() {
        controller.setSessionWindowFocused(false)
        lastState = nil
        pansCurrentScroll = false
    }

    public func shouldPanLocally(_ scroll: ScrollInput, requested: Bool) -> Bool {
        let startsGesture = scroll.scrollPhase == CGScrollPhase.mayBegin.rawValue
            || scroll.scrollPhase == CGScrollPhase.began.rawValue
        // Keep a gesture and its inertia together when the modifier changes.
        if scroll.momentumPhase == nil, startsGesture || scroll.scrollPhase == nil {
            pansCurrentScroll = requested
        }
        return pansCurrentScroll
    }

    /// Returns whether the picture and focus checks admitted the event.
    @discardableResult public func forward(
        _ event: ControllerMouseEvent, at position: CGPoint, in bounds: CGRect, focus: Focus,
        overLocalControls: Bool = false
    ) -> Bool {
        let aspectRatio = video.frameAspectRatio
        guard updateForwardingState(focus, hasPicture: aspectRatio != nil) == .enabled, let aspectRatio else { return false }
        // Metal fits the picture inside the native bounds while SwiftUI updates the view size.
        let picture = ControllerSessionEngine.pictureRect(in: bounds.size, aspectRatio: aspectRatio)
            .offsetBy(dx: bounds.minX, dy: bounds.minY)
        controller.mouse(event, at: position, in: picture, overLocalControls: overLocalControls)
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
