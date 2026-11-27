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

    public init(controller: ControllerSessionEngine, video: WebRTCVideo) {
        self.controller = controller
        self.video = video
    }

    public func updateFocus(_ focus: Focus) {
        controller.setSessionWindowFocused(focus == .focused)
        _ = updateForwardingState(focus)
    }

    public func stop() {
        controller.setSessionWindowFocused(false)
        lastState = nil
    }

    @discardableResult public func forward(
        _ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect, focus: Focus
    ) -> Bool {
        guard updateForwardingState(focus) == .enabled else { return false }
        controller.mouse(event, at: position, in: picture)
        return true
    }

    private func updateForwardingState(_ focus: Focus) -> ForwardingState {
        let state: ForwardingState
        if video.frameAspectRatio == nil {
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
