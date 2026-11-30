// Render the DMG window backgrounds for the two apps.
// Run from the repository root after changing the text: swift packaging/dmg/render-backgrounds.swift
// The layout matches scripts/dmg_layout.py: a 600 x 320 window with the app icon centred at (150, 148)
// and the Applications link at (450, 148).
import AppKit

let width = 600.0
let height = 320.0
let ink = NSColor(srgbRed: 0.18, green: 0.31, blue: 0.50, alpha: 1)
let hintInk = NSColor(srgbRed: 0.33, green: 0.40, blue: 0.50, alpha: 1)

func drawCentered(_ text: String, font: NSFont, color: NSColor, top: Double) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let size = (text as NSString).size(withAttributes: attributes)
    // AppKit's origin is bottom-left; `top` is measured from the top like Finder's icon positions.
    let origin = NSPoint(x: (width - size.width) / 2, y: height - top - size.height)
    (text as NSString).draw(at: origin, withAttributes: attributes)
}

func render(app: String) throws {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(height), bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw CocoaError(.featureUnsupported)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context

    NSGradient(
        starting: NSColor(srgbRed: 0.95, green: 0.97, blue: 0.99, alpha: 1),
        ending: NSColor(srgbRed: 0.86, green: 0.91, blue: 0.97, alpha: 1)
    )?.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: 90)

    NSColor(white: 1, alpha: 0.55).setFill()
    for centre in [150.0, 450.0] {
        NSBezierPath(ovalIn: NSRect(x: centre - 60, y: height - 148 - 60, width: 120, height: 120)).fill()
    }

    let arrow = NSBezierPath()
    arrow.lineWidth = 2.5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 258, y: height - 148))
    arrow.line(to: NSPoint(x: 340, y: height - 148))
    arrow.move(to: NSPoint(x: 330, y: height - 140))
    arrow.line(to: NSPoint(x: 340, y: height - 148))
    arrow.line(to: NSPoint(x: 330, y: height - 156))
    ink.setStroke()
    arrow.stroke()

    drawCentered("将 MacDesktop \(app) 拖到「应用程序」", font: .boldSystemFont(ofSize: 15), color: ink, top: 244)
    drawCentered("从旧版升级：先把「应用程序」里旧的 Host.app 和 Controller.app 移到废纸篓",
                 font: .systemFont(ofSize: 12), color: hintInk, top: 280)

    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: URL(fileURLWithPath: "packaging/dmg/background-\(app).png"))
}

for app in ["Host", "Controller"] {
    try render(app: app)
}
