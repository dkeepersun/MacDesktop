import SwiftUI

@MainActor
enum HostWindowLayout {
    static func permissionGuide<Content: View>(_ content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(width: 420, alignment: .leading)
    }

    /// As wide as a menu, whatever its rows say: long details wrap instead of widening the panel (DKS-547).
    static func menuPanel<Content: View>(_ content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 6)
            .padding(.horizontal, HostMenuMetrics.panelInset)
            .frame(width: HostMenuMetrics.width, alignment: .leading)
    }
}

/// The menu bar panel's rows, laid out like menu items (DKS-547): left-aligned across the whole width, with room for
/// the highlight on either side.
enum HostMenuMetrics {
    static let width: CGFloat = 320
    /// Between the panel's edge and a row's highlight.
    static let panelInset: CGFloat = 5
    /// Between a row's highlight and its text.
    static let rowInset: CGFloat = 9
    /// A status row's dot, and the space after it.
    static let statusDot: CGFloat = 7
    static let statusDotSpacing: CGFloat = 8
    /// From a status row's text to its title, past the dot.
    static var statusTitleIndent: CGFloat { statusDot + statusDotSpacing }
}
