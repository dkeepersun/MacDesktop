import AppKit
import Observation

/// Applies a previously decoded image at the supplied hotspot.
public typealias ApplyCursorImage = @MainActor (CGPoint) -> Void

@MainActor public protocol CursorDisplay: AnyObject {
    func prepareImage(_ data: Data) -> ApplyCursorImage?
    func restoreDefault()
}

@MainActor @Observable public final class SessionCursorDisplay: CursorDisplay {
    public private(set) var cursor: NSCursor?

    public init() {}

    public func prepareImage(_ data: Data) -> ApplyCursorImage? {
        guard let image = NSImage(data: data), image.isValid else { return nil }
        return { [weak self] point in self?.cursor = NSCursor(image: image, hotSpot: point) }
    }

    public func restoreDefault() { cursor = nil }
}
