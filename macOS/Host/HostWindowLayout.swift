import Observation
import SwiftUI

@MainActor
enum HostWindowLayout {
    /// The setup window (DKS-548 I3): its steps scroll, so the window fits small screens. The app makes it as tall as
    /// its steps up to `setupMaxFittedHeight`, when it opens and whenever the steps open or fold, which
    /// `contentHeightChanged` reports; in between the user can drag it taller or shorter. `scroll` brings step 1 into
    /// view.
    static func permissionGuide<Content: View>(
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

    /// How tall the app makes the setup window's content for steps `contentHeight` tall, on a screen whose visible
    /// area is `screenHeight` tall: the steps, between the minimum and the maximum, and never past the screen.
    static func setupHeight(contentHeight: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let ceiling = min(setupMaxFittedHeight, screenHeight - 80)
        return max(setupMinHeight, min(contentHeight, ceiling))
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
