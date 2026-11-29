import Foundation

/// What the shared display gives up first when the network cannot carry the full picture.
public enum SessionVideoPriority: String, Codable, CaseIterable, Sendable {
    /// Keep the resolution so text stays sharp; lower the frame rate first.
    case quality
    /// Keep the frame rate so dragging stays smooth; lower the resolution first.
    case smoothness

    public var title: String {
        switch self {
        case .quality: "画质优先"
        case .smoothness: "流畅优先"
        }
    }
}

/// The area the session picture fills on the controller in full screen, in points, and that screen's backing scale.
public struct ControllerScreen: Codable, Equatable, Sendable {
    public let width: Double
    public let height: Double
    public let scale: Double

    public init(width: Double, height: Double, scale: Double) {
        self.width = width
        self.height = height
        self.scale = scale
    }

    /// Whether a host can match this screen. A host treats any other value as no request.
    public var isValid: Bool {
        [width, height, scale].allSatisfy(\.isFinite)
            && (1...16_384).contains(width) && (1...16_384).contains(height) && (1...8).contains(scale)
    }
}

/// The controller's picture settings for the shared display, sent on the input channel.
///
/// The controller sends the whole request when the input channel opens and again after each change.
/// A host that predates this message drops it like any other unknown input-channel message.
public struct SessionVideoRequest: Codable, Equatable, Sendable {
    private enum Kind: String, Codable { case sessionVideo }
    package static let maxFrameBytes = 256
    private var type = Kind.sessionVideo
    public let priority: SessionVideoPriority
    /// The session window is hidden, so the host can stop encoding until the controller resumes.
    public let paused: Bool
    /// Asks the host to switch the shared display to a mode shaped like the controller's full screen (DKS-269).
    /// Absent outside full screen or with the setting off, and the host then restores its own mode.
    /// Hosts before DKS-269 ignore the field and keep applying `priority` and `paused`.
    public let matchScreen: ControllerScreen?

    public init(priority: SessionVideoPriority, paused: Bool, matchScreen: ControllerScreen? = nil) {
        self.priority = priority
        self.paused = paused
        self.matchScreen = matchScreen
    }
}
