import SwiftUI
import Testing

/// The setup window keeps its width; its steps scroll, so it takes any height from its minimum up, and its ideal
/// height, which the app opens it at, is the steps' (DKS-548 I3).
@Test @MainActor func setupViewKeepsItsWidthAndScrollsAnyHeight() {
    let compactGuide = NSHostingController(rootView: HostWindowLayout.setupView(
        Text("主机权限设置")
    ))
    let expandedGuide = NSHostingController(rootView: HostWindowLayout.setupView(
        VStack(alignment: .leading) {
            ForEach(0..<12) { _ in
                Text(String(repeating: "请在系统设置中授予主机屏幕录制和辅助功能权限。", count: 6))
            }
            Button("重启主机") {}
        }
    ))
    let compactIdeal = compactGuide.view.fittingSize
    let expandedIdeal = expandedGuide.view.fittingSize

    #expect(compactIdeal.width == HostWindowLayout.setupWidth)
    #expect(expandedIdeal.width == HostWindowLayout.setupWidth)
    #expect(compactIdeal.height == HostWindowLayout.setupMinHeight)
    #expect(expandedIdeal.height > HostWindowLayout.setupMaxFittedHeight)
    // A window of any height from the minimum scrolls the steps; below it, the minimum.
    #expect(expandedGuide.sizeThatFits(in: CGSize(width: 50, height: 50))
        == CGSize(width: HostWindowLayout.setupWidth, height: HostWindowLayout.setupMinHeight))
    #expect(expandedGuide.sizeThatFits(in: CGSize(width: 900, height: 300))
        == CGSize(width: HostWindowLayout.setupWidth, height: 300))
}

/// Like a menu, the panel keeps one width and a long detail wraps onto more lines (DKS-547).
@Test @MainActor func menuPanelKeepsItsWidthAndWrapsLongDetails() {
    let compactPanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text("主机")
    ))
    let longPanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text(String(repeating: "连不上 · 网络连接已中断，请检查本机网络。", count: 4))
    ))
    let compact = compactPanel.sizeThatFits(in: CGSize(width: 50, height: 100))
    let long = longPanel.sizeThatFits(in: CGSize(width: 900, height: 1000))

    #expect(compact.width == 320)
    #expect(long.width == 320)
    #expect(long.height > compact.height * 2)
}

/// DKS-592: where the setup window goes when its steps open or fold. A 28 pt title bar; the screen is 900 pt tall, with
/// a 25 pt menu bar and, unless a test says otherwise, an 80 pt Dock below.
@MainActor struct SetupWindowFrameTests {
    static let titleBar: CGFloat = 28
    static let screen = CGRect(x: 0, y: 80, width: 1440, height: 795)
    let minimum = HostWindowLayout.setupMinHeight, maximum = HostWindowLayout.setupMaxFittedHeight

    /// The window whose bottom edge is at `y` and whose content is `content` tall.
    func window(y: CGFloat, content: CGFloat) -> CGRect {
        CGRect(x: 300, y: y, width: HostWindowLayout.setupWidth, height: content + Self.titleBar)
    }

    /// The window whose top edge is at `top`.
    func window(top: CGFloat, content: CGFloat) -> CGRect { window(y: top - Self.titleBar - content, content: content) }

    func fit(_ frame: CGRect, to content: CGFloat, from previous: CGFloat? = nil, screen: CGRect = Self.screen,
             userSized: Bool = false) -> CGRect {
        HostWindowLayout.setupFrame(frame, titleBarHeight: Self.titleBar, contentHeight: content,
                                    previousContentHeight: previous, visibleFrame: screen, userSizedHeight: userSized)
    }

    /// Not dragged: as tall as its steps, between the minimum and the fitted maximum, with its top edge where it is.
    @Test func followsItsStepsWithItsTopEdgeKept() {
        let open = window(top: 828, content: 400)
        #expect(fit(open, to: 500, from: 400) == window(top: 828, content: 500))
        #expect(fit(open, to: 300, from: 400) == window(top: 828, content: 300))
        #expect(fit(open, to: 120, from: 400) == window(top: 828, content: minimum))
        #expect(fit(open, to: 900, from: 400) == window(top: 828, content: maximum))
        // Opening: nothing measured before.
        #expect(fit(open, to: 500) == window(top: 828, content: 500))
        // The same height leaves the window where it is.
        #expect(fit(open, to: 400.4, from: 400) == open)
    }

    /// Against the bottom of the screen, with the Dock hidden: the window grows upwards instead of past the bottom.
    @Test func atTheBottomOfTheScreenItMovesUp() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let low = window(y: 0, content: minimum)
        #expect(fit(low, to: 500, from: minimum, screen: screen) == window(y: 0, content: 500))
        let lowish = window(y: 100, content: minimum)
        #expect(fit(lowish, to: 500, from: minimum, screen: screen) == window(y: 0, content: 500))
        // With room below, it grows down as usual.
        let high = window(top: 875, content: minimum)
        #expect(fit(high, to: 500, from: minimum, screen: screen) == window(top: 875, content: 500))
    }

    /// Dragged down to the Dock: the window grows above it, not behind it.
    @Test func aboveTheDock() {
        let onTheDock = window(y: 80, content: minimum)
        #expect(fit(onTheDock, to: 600, from: minimum) == window(y: 80, content: 600))
        let nearTheDock = window(y: 150, content: 300)
        #expect(fit(nearTheDock, to: 600, from: 300) == window(y: 80, content: 600))
    }

    /// Steps taller than the whole screen: the window fills the visible area, between the menu bar and the Dock, and
    /// the steps scroll.
    @Test func stepsTallerThanTheScreen() {
        let small = CGRect(x: 0, y: 70, width: 1280, height: 500)
        let open = window(y: 200, content: minimum)
        let filled = fit(open, to: 2000, from: minimum, screen: small)
        #expect(filled == CGRect(x: 300, y: 70, width: HostWindowLayout.setupWidth, height: 500))
        // A dragged window that showed all its steps grows no further either.
        #expect(fit(open, to: 2000, from: 250, screen: small, userSized: true) == filled)
        // A visible area shorter than the window's minimum: the minimum, with its top at the area's top.
        let tiny = CGRect(x: 0, y: 70, width: 1280, height: 200)
        #expect(fit(window(y: 0, content: 300), to: 2000, from: 300, screen: tiny) == window(top: 270, content: minimum))
    }

    /// Dragged shorter than its steps, which scroll: they open or fold, and the window keeps the user's height, also
    /// while 「换一个…」 shows and hides its progress.
    @Test func aWindowDraggedShorterStaysAsItIs() {
        let dragged = window(y: 400, content: 300)
        for (content, previous) in [(520.0, 500.0), (500, 520), (900, 500), (minimum, 900)] {
            #expect(fit(dragged, to: content, from: previous, userSized: true) == dragged, "\(previous) → \(content)")
        }
    }

    /// Dragged taller than its steps: they fold and it does not shrink; they grow within it and it stays.
    @Test func aWindowDraggedTallerNeverShrinks() {
        let dragged = window(y: 100, content: 700)
        for (content, previous) in [(300.0, 500.0), (600, 500), (900, 500)] {
            #expect(fit(dragged, to: content, from: previous, userSized: true) == dragged, "\(previous) → \(content)")
        }
    }

    /// Dragged to show all its steps: when they grow past it, it grows with them, as far as the fitted maximum and
    /// above the Dock, and when they fold back it keeps that height: it does not jump back and forth.
    @Test func aDraggedWindowGrowsWithStepsThatAllShowed() {
        let dragged = window(top: 728, content: 400)
        let grown = fit(dragged, to: 500, from: 380, userSized: true)
        #expect(grown == window(top: 728, content: 500))
        #expect(fit(grown, to: 380, from: 500, userSized: true) == grown)
        #expect(fit(grown, to: 520, from: 500, userSized: true) == window(top: 728, content: 520))
        // The fitted maximum would reach behind the Dock: the window moves up.
        #expect(fit(dragged, to: 900, from: 400, userSized: true) == window(y: 80, content: maximum))
    }
}
