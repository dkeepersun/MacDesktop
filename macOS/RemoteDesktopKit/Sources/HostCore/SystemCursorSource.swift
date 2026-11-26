import AppKit
import RemoteCore

@MainActor public protocol CursorSource: AnyObject {
    func start(_ sample: @escaping (CursorShape) -> Void)
    func stop()
}

@MainActor public final class SystemCursorSource: CursorSource {
    private var sampling: Task<Void, Never>?

    public init() {}

    public func start(_ sample: @escaping (CursorShape) -> Void) {
        stop()
        sampling = Task {
            var last: CursorShape?
            while !Task.isCancelled {
                if let cursor = NSCursor.currentSystem, let data = cursor.image.tiffRepresentation {
                    let point = cursor.hotSpot
                    if last?.image != data || last?.hotSpotX != point.x || last?.hotSpotY != point.y {
                        last = CursorShape(image: data, hotSpotX: point.x, hotSpotY: point.y)
                    }
                    if let last { sample(last) }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    public func stop() {
        sampling?.cancel()
        sampling = nil
    }
}
