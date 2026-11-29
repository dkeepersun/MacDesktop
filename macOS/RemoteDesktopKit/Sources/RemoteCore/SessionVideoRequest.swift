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

    public init(priority: SessionVideoPriority, paused: Bool) {
        self.priority = priority
        self.paused = paused
    }
}
