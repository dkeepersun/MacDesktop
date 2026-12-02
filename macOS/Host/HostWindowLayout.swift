import Observation
import SwiftUI

@MainActor
enum HostWindowLayout {
    /// The setup window's content (DKS-548 I3): its steps scroll, so the window fits small screens. The app sizes the
    /// window to its steps with `setupFrame`, when it opens and whenever the steps open or fold, which
    /// `contentHeightChanged` reports; the user can drag it taller or shorter. `scroll` brings step 1 into view.
    static func setupView<Content: View>(
        _ content: Content, scroll: HostSetupScroll? = nil, contentHeightChanged: @escaping (CGFloat) -> Void = { _ in }
    ) -> some View {
        HostSetupScrollView(content: content, scroll: scroll, contentHeightChanged: contentHeightChanged)
    }

    /// As wide as before it scrolled: the steps are 380 pt wide.
    static let setupWidth: CGFloat = 420
    /// Room for the progress line and the start of step 1.
    static let setupMinHeight: CGFloat = 260
    /// The app fits the window to its steps no taller than this, nor than the screen allows; taller steps scroll.
    static let setupMaxFittedHeight: CGFloat = 640
    /// Step 1 of `HostSetup`, which `HostSetupScroll.showAccount()` scrolls to.
    static let setupAccountStepID = "account"

    /// Where the setup window goes, from `frame`, when its steps become `contentHeight` tall (DKS-592). They were
    /// `previousContentHeight` tall, or nil before the window was first fitted. `titleBarHeight` is the frame's height
    /// above the content.
    ///
    /// - Until the user drags its height, the window is as tall as its steps, between `setupMinHeight` and
    ///   `setupMaxFittedHeight`.
    /// - Once `userSizedHeight`, it keeps the user's height: it never shrinks, and it grows, up to the same fitted
    ///   height, only when steps that all showed grow past it. A window the user left scrolling stays as it is.
    /// - It is never taller than `visibleFrame`, the screen without the menu bar and the Dock. It keeps its top edge,
    ///   and moves up as far as its bottom would otherwise leave `visibleFrame`.
    ///
    /// When the height stays, `frame` comes back unchanged, also where it is partly off the visible area.
    static func setupFrame(
        _ frame: CGRect, titleBarHeight: CGFloat, contentHeight: CGFloat, previousContentHeight: CGFloat?,
        visibleFrame: CGRect, userSizedHeight: Bool
    ) -> CGRect {
        let current = frame.height - titleBarHeight
        var height = max(setupMinHeight, min(contentHeight, setupMaxFittedHeight))
        if userSizedHeight {
            guard let previousContentHeight, contentHeight > previousContentHeight,
                  previousContentHeight <= current + 0.5, height > current else { return frame }
        }
        // The screen's limit wins over the steps', not over the window's minimum.
        height = max(setupMinHeight, min(height, visibleFrame.height - titleBarHeight))
        guard abs(height - current) >= 1 else { return frame }
        let frameHeight = height + titleBarHeight
        var y = frame.maxY - frameHeight
        if y < visibleFrame.minY {
            // Up until the bottom is in the visible area; a window taller than it keeps its top at the area's top.
            y = min(visibleFrame.minY, visibleFrame.maxY - frameHeight)
        }
        return CGRect(x: frame.minX, y: y, width: frame.width, height: frameHeight)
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

/// Asks the setup window to show step 1, where the account is: the menu's account row opens the window there
/// (DKS-585), also when the window is open and scrolled down.
@MainActor @Observable final class HostSetupScroll {
    private(set) var accountRequests = 0

    func showAccount() { accountRequests += 1 }
}

private struct HostSetupScrollView<Content: View>: View {
    let content: Content
    let scroll: HostSetupScroll?
    let contentHeightChanged: (CGFloat) -> Void
    /// The requests already scrolled for: the window opening again later keeps where the user left it.
    @State private var handledRequests = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                content
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
                    .frame(width: HostWindowLayout.setupWidth, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeightChanged($0) }
            }
            // Also when the window opens for the request: `task` runs on appearing and on each new request, and
            // scrolls only for one it has not handled.
            .task(id: scroll?.accountRequests ?? 0) {
                let requests = scroll?.accountRequests ?? 0
                guard requests > handledRequests else { return }
                handledRequests = requests
                proxy.scrollTo(HostWindowLayout.setupAccountStepID, anchor: .top)
            }
        }
        .frame(width: HostWindowLayout.setupWidth)
        .frame(minHeight: HostWindowLayout.setupMinHeight, maxHeight: .infinity)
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
