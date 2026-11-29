import AppKit
import CryptoKit
import RemoteCore

@MainActor public protocol CursorSource: AnyObject {
    func start(_ sample: @escaping (CursorShape) async -> Void)
    func stop()
}

@MainActor public final class SystemCursorSource: CursorSource {
    private var polling: Task<Void, Never>?
    private var lastImage: (tiff: Data, size: NSSize, hash: String, bytes: Data)?

    public init() {}

    func shape(for cursor: NSCursor) -> CursorShape? {
        let image = cursor.image
        guard let tiff = image.tiffRepresentation else { return nil }
        if let lastImage, lastImage.tiff == tiff, lastImage.size == image.size {
            return CursorShape(hash: lastImage.hash, hotSpotX: cursor.hotSpot.x, hotSpotY: cursor.hotSpot.y, image: lastImage.bytes)
        }
        let representations = NSBitmapImageRep.imageReps(with: tiff)
        // AppKit may return pixel-sized TIFF representations for a point-sized NSImage.
        for representation in representations { representation.size = image.size }
        // Uncompressed system cursors reach 600 KB and would hold up input echoes on the shared channel.
        let lzw = NSBitmapImageRep.TIFFCompression.lzw.rawValue
        guard let bytes = NSBitmapImageRep.representationOfImageReps(
            in: representations, using: .tiff, properties: [.compressionMethod: lzw]
        ) else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        lastImage = (tiff, image.size, hash, bytes)
        return CursorShape(hash: hash, hotSpotX: cursor.hotSpot.x, hotSpotY: cursor.hotSpot.y, image: bytes)
    }

    public func start(_ sample: @escaping (CursorShape) async -> Void) {
        stop()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let cursor = NSCursor.currentSystem, let shape = self.shape(for: cursor) {
                    await sample(shape)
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
