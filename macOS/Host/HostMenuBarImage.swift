import AppKit
import HostCore

/// The menu bar images of the host: the template from macOS/Icons/HostMenuBar.svg (DKS-522), with a coloured mark
/// for every state except idle. Each state's image is made once and kept (DKS-529).
@MainActor enum HostMenuBarImage {
    private static var cache: [HostMenuIcon: NSImage] = [:]

    /// The image for `icon`, the same object every time. Nil while the asset catalog has no `MenuBarIcon`.
    /// The idle image is the template itself; the others are drawn in colour.
    static func image(for icon: HostMenuIcon) -> NSImage? {
        if let image = cache[icon] { return image }
        guard let glyph = NSImage(named: "MenuBarIcon") else { return nil }
        let image = HostMenuBadge(icon).map { $0.image(over: glyph) } ?? glyph
        cache[icon] = image
        return image
    }
}

/// A coloured mark at the lower right of the menu bar monitor for every state except idle.
/// Shape tells the states apart as well as colour: a ring while connecting, a dot during a session,
/// and a dot with an exclamation mark on error.
enum HostMenuBadge {
    case connecting, active, error

    init?(_ icon: HostMenuIcon) {
        switch icon {
        case .idle: return nil
        case .connecting: self = .connecting
        case .active: self = .active
        case .error: self = .error
        }
    }

    /// Where the mark sits in the 18 pt template, measured from the top left. Every edge of the mark is on a whole
    /// point, so it is sharp at @1x as well as @2x (DKS-529): a 7 pt disc, centred on a pixel's middle so that a
    /// 1 pt stroke through it is one whole column.
    static let disc = CGRect(x: 10, y: 10, width: 7, height: 7)
    /// The clear space cut out of the monitor around the mark.
    private static let gap = 1.0
    /// The connecting ring's outer rim. Yellow alone is faint on a light menu bar, so there the rim is dark amber;
    /// on a dark one the whole ring is yellow.
    private static let ringRim = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .systemYellow : NSColor(srgbRed: 0.6, green: 0.4, blue: 0, alpha: 1)
    }

    /// Draws when the menu bar draws it, so the monitor and the colours follow the menu bar's light or dark appearance
    /// like a template would.
    func image(over glyph: NSImage) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            context.setBlendMode(.sourceAtop)
            context.setFillColor(NSColor.labelColor.cgColor)
            context.fill(rect)
            Self.cut(Self.disc.insetBy(dx: -Self.gap, dy: -Self.gap), in: context)
            context.endTransparencyLayer()
            context.setBlendMode(.normal)
            draw(in: context)
            return true
        }
        image.isTemplate = false
        return image
    }

    private func draw(in context: CGContext) {
        let disc = Self.disc
        switch self {
        case .connecting:
            // A 1 pt rim, 1 pt of yellow and a 3 pt hole. The hole is cut in a layer of its own, leaving the menu bar
            // behind it alone.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setFillColor(Self.ringRim.cgColor)
            context.fillEllipse(in: disc)
            context.setFillColor(NSColor.systemYellow.cgColor)
            context.fillEllipse(in: disc.insetBy(dx: 1, dy: 1))
            Self.cut(disc.insetBy(dx: 2, dy: 2), in: context)
            context.endTransparencyLayer()
        case .active:
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fillEllipse(in: disc)
        case .error:
            context.setFillColor(NSColor.systemOrange.cgColor)
            context.fillEllipse(in: disc)
            // The middle column of the disc: a 3 pt bar, a 1 pt gap and a 1 pt dot.
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: disc.midX - 0.5, y: disc.minY + 1, width: 1, height: 3))
            context.fill(CGRect(x: disc.midX - 0.5, y: disc.minY + 5, width: 1, height: 1))
        }
    }

    /// Clears a circle from what the current transparency layer holds.
    private static func cut(_ circle: CGRect, in context: CGContext) {
        context.saveGState()
        context.setBlendMode(.destinationOut)
        context.setFillColor(.black) // destination-out keeps 1 - alpha, so the cut needs an opaque fill
        context.fillEllipse(in: circle)
        context.restoreGState()
    }
}
