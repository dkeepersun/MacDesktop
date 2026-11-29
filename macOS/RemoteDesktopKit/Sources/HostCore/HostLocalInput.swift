import CoreGraphics
import Foundation

public enum HostLocalInput {
    /// How long ago the Mac mini's keyboard, mouse or trackpad was last used (DKS-276).
    public static func secondsSinceLastInput() -> TimeInterval {
        // kCGAnyInputEventType
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }
}
