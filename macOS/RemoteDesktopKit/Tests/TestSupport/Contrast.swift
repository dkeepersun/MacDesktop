import AppKit

/// WCAG 2's contrast ratio (DKS-548): 4.5:1 is AA for body text, 3:1 for large text.
public enum Contrast {
    public static let bodyText = 4.5

    /// `foreground` drawn over the opaque `background`, both resolved in `appearance`; the foreground's alpha blends.
    public static func ratio(_ foreground: NSColor, on background: NSColor, in appearance: NSAppearance.Name) -> Double {
        var result = 0.0
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            result = ratio(foreground.cgColor, on: background.cgColor)
        }
        return result
    }

    /// Both converted to sRGB; the foreground's alpha blends over the background, whose own alpha is ignored.
    public static func ratio(_ foreground: CGColor, on background: CGColor) -> Double {
        let front = components(foreground), back = components(background)
        let alpha = front[3]
        let blended = (0..<3).map { front[$0] * alpha + back[$0] * (1 - alpha) }
        let lighter = max(luminance(blended), luminance(back)), darker = min(luminance(blended), luminance(back))
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Red, green, blue and alpha in sRGB, clamped to 0...1.
    private static func components(_ color: CGColor) -> [Double] {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            color.converted(to: $0, intent: .defaultIntent, options: nil)
        }
        let values = (srgb?.components ?? [0, 0, 0, 1]).map { min(1, max(0, Double($0))) }
        return values.count == 4 ? values : [values[0], values[0], values[0], values.last ?? 1]
    }

    private static func luminance(_ rgb: [Double]) -> Double {
        let linear = rgb.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
