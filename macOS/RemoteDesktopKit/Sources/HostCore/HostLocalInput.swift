import CoreGraphics
import Foundation

public enum HostLocalInput {
    /// How long ago the Mac mini's keyboard, mouse or trackpad was last used (DKS-276).
    public static func secondsSinceLastInput() -> TimeInterval {
        // kCGAnyInputEventType (~0) is a C macro, not a CGEventType case. CGEventType is an imported C enum,
        // whose init?(rawValue:) accepts any UInt32 and never returns nil, so the force unwrap cannot trap.
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }
}
