import AppKit
import SwiftUI

/// Text colours that read at WCAG AA's 4.5:1 for body text, light and dark, on the backgrounds the windows draw
/// (DKS-548 I1, I2). The system's own fall short in light mode: `secondaryLabelColor` is 3.9:1 on the grouped form's
/// rows, `systemRed` 3.6:1 and `systemOrange` 2.3:1 on white; in dark mode `systemRed` is 3.8:1 on the rows.
public enum ReadableTextColor {
    /// An explanation under a setting or a step: greyer than the text it explains, as `secondaryLabelColor` is, but
    /// darker in light mode.
    public static let note = dynamic(light: NSColor(white: 0, alpha: 0.6), dark: NSColor(white: 1, alpha: 0.55))
    /// Something that went wrong, such as a share code that could not be made.
    public static let error = dynamic(light: NSColor(srgbRed: 0.8, green: 0.13, blue: 0.13, alpha: 1),
                                      dark: NSColor(srgbRed: 1, green: 0.45, blue: 0.43, alpha: 1))
    /// Something to know before connecting, such as a host card's 「已锁屏」.
    public static let warning = dynamic(light: NSColor(srgbRed: 0.7, green: 0.33, blue: 0, alpha: 1),
                                        dark: NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 1))

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

/// The same colours for SwiftUI: built on the `NSColor`s, they follow the window's appearance.
extension Color {
    public static let noteText = Color(nsColor: ReadableTextColor.note)
    public static let errorText = Color(nsColor: ReadableTextColor.error)
    public static let warningText = Color(nsColor: ReadableTextColor.warning)
}

/// What a note says: an explanation, or what went wrong.
public enum NoteTone: Sendable {
    case note, error
}

extension View {
    /// An explanation under a setting or a step in the settings and setup windows (DKS-548 I1): the callout size
    /// rather than the caption's 10 pt, in `ReadableTextColor.note` or `.error`, wrapping rather than cut short.
    public func noteStyle(_ tone: NoteTone = .note) -> some View {
        font(.callout)
            .foregroundStyle(tone == .error ? Color.errorText : Color.noteText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
