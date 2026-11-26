import AppKit
import CryptoKit
import RemoteCore

@MainActor public protocol CursorSource: AnyObject {
    func start(_ sample: @escaping (CursorShape) -> Void)
    func stop()
}

@MainActor public final class SystemCursorSource: CursorSource {
    private var polling: Task<Void, Never>?

    public init() {}

    public func start(_ sample: @escaping (CursorShape) -> Void) {
        stop()
        polling = Task {
            var previous: CursorShape?
            while !Task.isCancelled {
                if let cursor = NSCursor.currentSystem, let image = cursor.image.tiffRepresentation {
                    let hash: String
                    if let previous, previous.image == image {
                        hash = previous.hash
                    } else {
                        hash = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
                    }
                    let shape = CursorShape(hash: hash, hotSpotX: cursor.hotSpot.x, hotSpotY: cursor.hotSpot.y, image: image)
                    previous = shape
                    sample(shape)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    public func stop() {
        polling?.cancel()
        polling = nil
    }
}
