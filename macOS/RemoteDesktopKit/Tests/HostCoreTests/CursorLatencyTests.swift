import AppKit
@testable import HostCore
import RemoteCore
import Testing

@Test @MainActor func systemCursorImageIsCompressedWithoutLosingResolutions() throws {
    // The system arrow is 28 × 40 pt with 1x, 2x, 5x and 10x pixel representations.
    let image = NSImage(size: NSSize(width: 28, height: 40))
    var uncompressedBytes = 0
    for scale in [1, 2, 5, 10] {
        let width = 28 * scale, height = 40 * scale
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4, bitsPerPixel: 32
        ))
        let pixels = try #require(bitmap.bitmapData)
        pixels.update(repeating: 0, count: width * height * 4)
        // A filled arrow-like wedge on a transparent background.
        for y in 0..<height {
            for x in 0..<min(width, y * width / height + 1) {
                let offset = (y * width + x) * 4
                pixels[offset] = 0; pixels[offset + 1] = 0; pixels[offset + 2] = 0; pixels[offset + 3] = 255
            }
        }
        bitmap.size = image.size
        image.addRepresentation(bitmap)
        uncompressedBytes += width * height * 4
    }
    let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 4, y: 4))

    let shape = try #require(SystemCursorSource().shape(for: cursor))
    let bytes = try #require(shape.image)
    #expect(bytes.count < uncompressedBytes / 8)
    let decoded = try #require(NSImage(data: bytes))
    #expect(decoded.size == NSSize(width: 28, height: 40))
    #expect(Set(decoded.representations.map(\.pixelsWide)) == [28, 56, 140, 280])
    let largest = try #require(decoded.representations.compactMap { $0 as? NSBitmapImageRep }.max { $0.pixelsWide < $1.pixelsWide })
    #expect(largest.colorAt(x: 0, y: 399)?.alphaComponent == 1)
    #expect(largest.colorAt(x: 279, y: 0)?.alphaComponent == 0)
}
