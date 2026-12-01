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
    let shape = try #require(SystemCursorSource.encode(image, hotSpot: NSPoint(x: 4, y: 4)))
    let bytes = try #require(shape.image)
    #expect(bytes.count < uncompressedBytes / 8)
    let decoded = try #require(NSImage(data: bytes))
    #expect(decoded.size == NSSize(width: 28, height: 40))
    #expect(Set(decoded.representations.map(\.pixelsWide)) == [28, 56, 140, 280])
    let largest = try #require(decoded.representations.compactMap { $0 as? NSBitmapImageRep }.max { $0.pixelsWide < $1.pixelsWide })
    #expect(largest.colorAt(x: 0, y: 399)?.alphaComponent == 1)
    #expect(largest.colorAt(x: 279, y: 0)?.alphaComponent == 0)
}

/// The cursor on screen. Like `NSCursor.currentSystem`, every read returns a new cursor and image.
@MainActor private final class ScreenCursor {
    var fill: UInt8 = 0x20
    var hotSpot = 1.0
    /// Every read shows the next frame.
    var animates = false
    var samples: [CursorShape] = []

    func read() -> NSCursor? {
        defer { if animates { fill &+= 1 } }
        let image = NSImage(size: NSSize(width: 16, height: 16))
        for scale in [1, 2] {
            let side = 16 * scale
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: side * 4, bitsPerPixel: 32
            ), let pixels = bitmap.bitmapData else { return nil }
            pixels.update(repeating: fill, count: side * side * 4)
            bitmap.size = image.size
            image.addRepresentation(bitmap)
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: hotSpot, y: hotSpot))
    }

    func source(encodingWith spy: EncoderSpy) -> SystemCursorSource {
        let source = SystemCursorSource(currentCursor: { [unowned self] in read() }, interval: .milliseconds(1),
                                        encode: spy.encode)
        source.start { [unowned self] in samples.append($0) }
        return source
    }
}

/// Records each encode and whether it ran on the main thread. While `held` is set, encodes wait.
private final class EncoderSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(hotSpotX: Double, onMainThread: Bool)] = []
    private var isHeld = false

    var calls: [(hotSpotX: Double, onMainThread: Bool)] { lock.withLock { recorded } }
    var held: Bool {
        get { lock.withLock { isHeld } }
        set { lock.withLock { isHeld = newValue } }
    }

    func encode(_ image: NSImage, hotSpot: NSPoint) -> CursorShape? {
        lock.withLock { recorded.append((hotSpot.x, pthread_main_np() != 0)) }
        let deadline = Date().addingTimeInterval(5)
        while held && Date() < deadline { usleep(1_000) }
        return SystemCursorSource.encode(image, hotSpot: hotSpot)
    }
}

@Test @MainActor func cursorSourceEncodesOnlyChangedCursorsAndNeverOnTheMainThread() async throws {
    let screen = ScreenCursor()
    let spy = EncoderSpy()
    let source = screen.source(encodingWith: spy)
    defer { source.stop() }

    try await waitFor { screen.samples.count >= 10 }
    #expect(screen.samples.count >= 10)
    #expect(Set(screen.samples.map(\.hash)).count == 1)
    #expect(spy.calls.count == 1)

    // Other pixels at the same hot spot, then the same pixels at another hot spot.
    let first = try #require(screen.samples.first)
    screen.fill = 0x40
    try await waitFor { screen.samples.count >= 10 && screen.samples.suffix(10).allSatisfy { $0.hash != first.hash } }
    screen.hotSpot = 2
    try await waitFor { screen.samples.suffix(10).allSatisfy { $0.hotSpotX == 2 } }
    #expect(screen.samples.last?.hash != first.hash)
    #expect(screen.samples.last?.hotSpotX == 2)
    #expect(spy.calls.map(\.hotSpotX) == [1, 1, 2])
    #expect(spy.calls.allSatisfy { !$0.onMainThread })
}

@Test @MainActor func cursorSourceDropsAShapeThatChangedWhileEncoding() async throws {
    let screen = ScreenCursor()
    let spy = EncoderSpy()
    spy.held = true
    let source = screen.source(encodingWith: spy)
    defer { source.stop() }

    try await waitFor { spy.calls.count == 1 }
    try #require(spy.calls.count == 1)
    screen.fill = 0x40
    spy.held = false
    try await waitFor { screen.samples.count >= 3 }
    let shown = try #require(screen.read())
    let expected = try #require(SystemCursorSource.encode(shown.image, hotSpot: shown.hotSpot))
    #expect(screen.samples.count >= 3)
    #expect(screen.samples.allSatisfy { $0 == expected })
    #expect(spy.calls.count == 2)
}

@Test @MainActor func cursorSourceStillSendsACursorThatChangesDuringEveryEncode() async throws {
    let screen = ScreenCursor()
    screen.animates = true
    let spy = EncoderSpy()
    let source = screen.source(encodingWith: spy)
    defer { source.stop() }

    try await waitFor { screen.samples.count >= 3 }
    #expect(screen.samples.count >= 3)
    // Each frame is dropped once for the next one, which is sent even though the cursor has moved on again.
    #expect(spy.calls.count <= 2 * screen.samples.count + 2)
}
