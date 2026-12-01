import ControllerCore
import Testing

// DKS-545: when the session window's control bar comes out and goes away.
struct SessionControlBarTests {
    private let start = ContinuousClock.now

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    @Test func restingAtTheTopEdgeBringsTheBarOut() {
        var bar = SessionControlBar()
        bar.pointerMoved(.topEdge, at: at(0))
        #expect(!bar.isShown)
        #expect(bar.deadline == at(350))
        bar.pointerMoved(.topEdge, at: at(200))
        bar.update(at: at(349))
        #expect(!bar.isShown)
        // The pointer may lie still: the window calls `update` at the deadline.
        bar.update(at: at(350))
        #expect(bar.isShown)
        #expect(bar.deadline == nil)
    }

    @Test func passingTheTopEdgeDoesNotBringTheBarOut() {
        var bar = SessionControlBar()
        // On the way up to the title bar, or down from it.
        bar.pointerMoved(.topEdge, at: at(0))
        bar.pointerMoved(.elsewhere, at: at(100))
        #expect(bar.deadline == nil)
        bar.update(at: at(1_000))
        #expect(!bar.isShown)
        // The bar is not there to be over while hidden.
        bar.pointerMoved(.bar, at: at(1_100))
        bar.update(at: at(2_000))
        #expect(!bar.isShown)
        #expect(bar.deadline == nil)
    }

    @Test func theBarStaysWhileThePointerIsOnItAndHidesAMomentAfter() {
        var bar = shown(at: 0)
        bar.pointerMoved(.bar, at: at(500))
        bar.update(at: at(60_000))
        #expect(bar.isShown)
        bar.pointerMoved(.elsewhere, at: at(61_000))
        #expect(bar.deadline == at(63_000))
        // Moving about the picture does not keep it out.
        bar.pointerMoved(.elsewhere, at: at(62_000))
        #expect(bar.deadline == at(63_000))
        bar.update(at: at(62_999))
        #expect(bar.isShown)
        bar.update(at: at(63_000))
        #expect(!bar.isShown)
        #expect(bar.deadline == nil)
    }

    @Test func comingBackBeforeItHidesKeepsTheBar() {
        var bar = shown(at: 0)
        bar.pointerMoved(.elsewhere, at: at(400))
        bar.pointerMoved(.bar, at: at(1_000))
        #expect(bar.deadline == nil)
        bar.update(at: at(10_000))
        #expect(bar.isShown)
        bar.pointerMoved(.elsewhere, at: at(10_000))
        bar.pointerMoved(.topEdge, at: at(11_000))
        bar.update(at: at(20_000))
        #expect(bar.isShown)
    }

    @Test func anOpenMenuKeepsTheBar() {
        var bar = shown(at: 0)
        bar.pointerMoved(.bar, at: at(500))
        bar.menuTracking(true, at: at(600))
        // The open menu takes the pointer: AppKit reports it nowhere in the window.
        bar.pointerMoved(.elsewhere, at: at(700))
        #expect(bar.deadline == nil)
        bar.update(at: at(30_000))
        #expect(bar.isShown)
        bar.menuTracking(false, at: at(30_000))
        #expect(bar.deadline == at(32_000))
        bar.update(at: at(32_000))
        #expect(!bar.isShown)
        // A menu opened elsewhere, such as the app's menu bar, does not keep the bar out.
        bar = shown(at: 40_000)
        bar.pointerMoved(.elsewhere, at: at(40_500))
        bar.menuTracking(true, at: at(41_000))
        #expect(bar.deadline == at(42_500))
        bar.update(at: at(42_500))
        #expect(!bar.isShown)
        bar.menuTracking(false, at: at(43_000))
        // A menu of the app's menu bar while the bar is hidden changes nothing.
        bar.menuTracking(true, at: at(44_000))
        bar.pointerMoved(.topEdge, at: at(44_000))
        bar.update(at: at(44_350))
        #expect(bar.isShown)
        #expect(bar.deadline == nil)
    }

    @Test func hidingResetsEverything() {
        var bar = shown(at: 0)
        bar.menuTracking(true, at: at(500))
        bar.hide()
        #expect(bar == SessionControlBar())
        bar.pointerMoved(.topEdge, at: at(1_000))
        bar.hide()
        bar.update(at: at(5_000))
        #expect(!bar.isShown)
    }

    @Test(arguments: [
        // In a window: only the strip right under the title bar.
        (0.0, 0.0, false, SessionControlBar.Pointer.topEdge),
        (5.9, 0.0, false, .topEdge),
        (6.0, 0.0, false, .elsewhere),
        (300.0, 0.0, false, .elsewhere),
        (-1.0, 0.0, false, .elsewhere),
        // Full screen with the menu bar sliding in: the strip covers its room too, and the bar comes out below it.
        (0.0, 28.0, false, .topEdge),
        (20.0, 28.0, false, .topEdge),
        (33.9, 28.0, false, .topEdge),
        (34.0, 28.0, false, .elsewhere),
        // 「隐藏菜单栏」 on a screen with a notch: only the notch is kept.
        (35.0, 32.0, false, .topEdge),
        (40.0, 32.0, false, .elsewhere),
        // Over the bar wins wherever it is.
        (20.0, 0.0, true, .bar),
        (2.0, 28.0, true, .bar),
    ])
    func whereThePointerIs(distance: Double, inset: Double, overBar: Bool, expected: SessionControlBar.Pointer) {
        #expect(SessionControlBar.pointer(distanceFromTop: distance, topInset: inset, overBar: overBar) == expected)
    }

    private func shown(at milliseconds: Int) -> SessionControlBar {
        var bar = SessionControlBar()
        bar.pointerMoved(.topEdge, at: at(milliseconds))
        bar.update(at: at(milliseconds) + SessionControlBar.revealDelay)
        return bar
    }
}
