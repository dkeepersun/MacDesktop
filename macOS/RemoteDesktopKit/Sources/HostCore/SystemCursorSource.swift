import AppKit
import CryptoKit
import RemoteCore

@MainActor public protocol CursorSource: AnyObject {
    func start(_ sample: @escaping (CursorShape) async -> Void)
    func stop()
}

/// What the main thread checks every poll to tell whether the cursor changed, without encoding the image:
/// the hot spot, the point size, the layout of every representation and the pixels of the smallest one.
/// `NSCursor.currentSystem` returns a new cursor and image on every call, so comparing objects would not work.
/// The smallest representation of the system arrow is 4.5 KB of the 580 KB of pixels across all of them.
private struct CursorFingerprint: Equatable {
    private let hotSpot: NSPoint
    private let size: NSSize
    private let layout: [Int]
    private let pixels: Data?
    /// Compared by object when the smallest representation is not a readable bitmap.
    private let image: NSImage?

    init(_ cursor: NSCursor) {
        let image = cursor.image
        hotSpot = cursor.hotSpot
        size = image.size
        let representations = image.representations
        var layout = representations.flatMap { [$0.pixelsWide, $0.pixelsHigh] }
        let smallest = representations.min { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        if let bitmap = smallest as? NSBitmapImageRep, !bitmap.isPlanar, let data = bitmap.bitmapData {
            layout += [bitmap.bitsPerPixel, bitmap.bytesPerRow, Int(bitmap.bitmapFormat.rawValue)]
            pixels = Data(bytes: data, count: bitmap.bytesPerPlane)
            self.image = nil
        } else {
            pixels = nil
            self.image = image
        }
        self.layout = layout
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hotSpot == rhs.hotSpot && lhs.size == rhs.size && lhs.layout == rhs.layout
            && lhs.pixels == rhs.pixels && lhs.image === rhs.image
    }
}

@MainActor public final class SystemCursorSource: CursorSource {
    typealias Encoder = @Sendable (NSImage, NSPoint) -> CursorShape?

    /// The polling loop hands each image it encodes to one background task and does not read it again.
    /// A fingerprint may keep the image only to compare it by object.
    private struct Handover: @unchecked Sendable {
        let image: NSImage
    }

    private let currentCursor: @MainActor () -> NSCursor?
    private let interval: Duration
    private let encode: Encoder
    private var polling: Task<Void, Never>?

    public convenience init() {
        self.init(currentCursor: { NSCursor.currentSystem })
    }

    init(currentCursor: @escaping @MainActor () -> NSCursor?, interval: Duration = .milliseconds(50),
         encode: @escaping Encoder = SystemCursorSource.encode) {
        self.currentCursor = currentCursor
        self.interval = interval
        self.encode = encode
    }

    /// Lossless multi-resolution TIFF of the cursor image and its SHA-256. Up to about 10 ms for a large cursor,
    /// so the host never runs it on the main thread, where it injects the controller's input (DKS-587).
    nonisolated static func encode(_ image: NSImage, hotSpot: NSPoint) -> CursorShape? {
        guard let tiff = image.tiffRepresentation else { return nil }
        let representations = NSBitmapImageRep.imageReps(with: tiff)
        // AppKit may return pixel-sized TIFF representations for a point-sized NSImage.
        for representation in representations { representation.size = image.size }
        // Uncompressed system cursors reach 600 KB and would hold up input echoes on the shared channel.
        let lzw = NSBitmapImageRep.TIFFCompression.lzw.rawValue
        guard let bytes = NSBitmapImageRep.representationOfImageReps(
            in: representations, using: .tiff, properties: [.compressionMethod: lzw]
        ) else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return CursorShape(hash: hash, hotSpotX: hotSpot.x, hotSpotY: hotSpot.y, image: bytes)
    }

    public func start(_ sample: @escaping (CursorShape) async -> Void) {
        stop()
        polling = Task { [weak self] in
            var last: (fingerprint: CursorFingerprint, shape: CursorShape?)?
            var retry: NSCursor?
            while !Task.isCancelled {
                guard let self else { return }
                if let cursor = retry ?? self.currentCursor() {
                    let isRetry = retry != nil
                    retry = nil
                    let fingerprint = CursorFingerprint(cursor)
                    if fingerprint != last?.fingerprint {
                        let handover = Handover(image: cursor.image)
                        let hotSpot = cursor.hotSpot
                        let encode = self.encode
                        let shape = await Task.detached(priority: .userInitiated) {
                            encode(handover.image, hotSpot)
                        }.value
                        guard !Task.isCancelled else { return }
                        // Encode a cursor that changed meanwhile at once rather than send one no longer shown.
                        // Only once in a row, so a cursor animating faster than it encodes is still sent.
                        if !isRetry, let current = self.currentCursor(), CursorFingerprint(current) != fingerprint {
                            retry = current
                            continue
                        }
                        last = (fingerprint, shape)
                    }
                    if let shape = last?.shape { await sample(shape) }
                }
                try? await Task.sleep(for: self.interval)
            }
        }
    }

    public func stop() {
        polling?.cancel()
        polling = nil
    }
}
