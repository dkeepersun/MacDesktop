import AppKit
import RemoteCore
import Testing
import TestSupport

/// DKS-548 I1, I2: the text colours read at 4.5:1 on every background the windows draw, light and dark. The UI
/// snapshots also measure the texts as rendered, against the pixels behind them.
@Suite struct ReadableTextColorTests {
    /// The window, a card, the area under a page, and the rows of a grouped form, which `Form` draws in a colour of its
    /// own: measured in the snapshots (macOS 26), #F8F8F8 light and #313131 dark.
    static let backgrounds: [(String, NSColor)] = [
        ("window", .windowBackgroundColor), ("control", .controlBackgroundColor), ("underPage", .underPageBackgroundColor),
        ("groupedRow", NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.193, alpha: 1)
                                                                : NSColor(white: 0.975, alpha: 1)
        }),
    ]

    @Test(arguments: [("note", ReadableTextColor.note), ("error", ReadableTextColor.error),
                      ("warning", ReadableTextColor.warning)])
    func readsAtAAOnEveryBackground(name: String, color: NSColor) {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (background, backgroundColor) in Self.backgrounds {
                let ratio = Contrast.ratio(color, on: backgroundColor, in: appearance)
                #expect(ratio >= Contrast.bodyText, "\(name) 在 \(appearance.rawValue) 的 \(background) 上只有 \(ratio):1")
            }
        }
    }

    /// The note stays greyer than the text it explains.
    @Test func theNoteIsQuieterThanTheLabel() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            #expect(Contrast.ratio(ReadableTextColor.note, on: .windowBackgroundColor, in: appearance)
                < Contrast.ratio(.labelColor, on: .windowBackgroundColor, in: appearance))
        }
    }
}
