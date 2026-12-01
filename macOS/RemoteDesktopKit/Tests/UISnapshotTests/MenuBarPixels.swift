import AppKit
import Testing

// The host's menu bar template and an off-screen bitmap to read it back from (DKS-529).

/// An 18 pt menu bar image drawn into a bitmap of `scale` pixels per point, row 0 at the top.
@MainActor struct Pixels {
    let rep: NSBitmapImageRep

    /// `template` draws the image the way the menu bar draws a template: in the label colour.
    init(_ image: NSImage, scale: Int, appearance: NSAppearance.Name, template: Bool = false) throws {
        rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 18 * scale, pixelsHigh: 18 * scale, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0,
            bitsPerPixel: 0))
        rep.size = NSSize(width: 18, height: 18)
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        let rect = NSRect(x: 0, y: 0, width: 18, height: 18)
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: rect)
            if template {
                NSColor.labelColor.set()
                rect.fill(using: .sourceAtop)
            }
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    subscript(x: Int, y: Int) -> NSColor {
        let clear = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        guard (0..<rep.pixelsWide).contains(x), (0..<rep.pixelsHigh).contains(y) else { return clear }
        return rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? clear
    }
}

/// `HostMenuBarImage` asks for `NSImage(named: "MenuBarIcon")`; the test bundle has no asset catalog, so this names
/// the images from the host's.
@MainActor enum MenuBarTemplate {
    static func load() {
        guard NSImage(named: "MenuBarIcon") == nil else { return }
        var assets = URL(filePath: #filePath)
        for _ in 0..<4 { assets.deleteLastPathComponent() }
        assets.append(path: "Host/Assets.xcassets/MenuBarIcon.imageset")
        let image = NSImage(size: NSSize(width: 18, height: 18))
        for file in ["MenuBarIcon-18.png", "MenuBarIcon-36.png"] {
            if let rep = NSImageRep(contentsOf: assets.appending(path: file)) {
                rep.size = NSSize(width: 18, height: 18)
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        image.setName("MenuBarIcon")
    }
}
