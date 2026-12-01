import Foundation

/// What a host reports about itself to the Go service, which passes it on in the device list for the
/// controllers of the same account (DKS-276).
public enum HostStatus: String, Codable, CaseIterable, Sendable {
    /// No session, and someone used the Mac mini's keyboard or mouse in the last two minutes.
    case localUserActive
    case screenLocked
    /// Screen recording is missing or only takes effect after a restart: a session would show no picture.
    case screenRecordingMissing
    /// Accessibility is missing: a session could watch but not control the Mac mini.
    case accessibilityMissing
    /// The host is in a session. The Go service names the controller in the host's `inUseBy`.
    case inSession
    /// The host is installing an update and refuses sessions until it is back (DKS-504).
    case updating
}

/// The controller in a session with a host, as the Go service names it in the device list.
public struct DeviceReference: Codable, Equatable, Sendable {
    public let name: String
    public let installationID: String

    public init(name: String, installationID: String) {
        self.name = name
        self.installationID = installationID
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case installationID = "installationId"
    }
}
