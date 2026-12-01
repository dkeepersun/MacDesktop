import CoreGraphics

/// When the session window's control bar shows (DKS-545).
///
/// The bar stays out of the picture until the pointer rests in a thin strip along its top edge, so moving the pointer
/// past the top on the way to the title bar or to the Mac mini's menu bar does not bring it out. It hides a moment
/// after the pointer left it, and stays while one of its menus is open. In full screen the strip also covers the
/// space kept for the menu bar the system slides in (`topInset`), so the bar comes out right below it; with the menu
/// bar hidden (the 「隐藏菜单栏」 setting) the inset is only the notch, and the bar sits at the top of the screen.
///
/// The session window feeds it where the pointer is and calls `update(at:)` at `deadline`; nothing here forwards or
/// blocks input. While hidden the bar is not in the window at all.
public struct SessionControlBar: Equatable, Sendable {
    public typealias Instant = ContinuousClock.Instant

    /// How tall the strip along the top of the picture is, below `topInset`.
    public static let edgeHeight: CGFloat = 6
    /// How long the pointer rests in the strip before the bar comes out.
    public static let revealDelay: Duration = .milliseconds(350)
    /// How long the bar stays after the pointer left it.
    public static let hideDelay: Duration = .seconds(2)

    public enum Pointer: Equatable, Sendable {
        /// In the strip along the top edge.
        case topEdge
        /// Over the bar while it shows.
        case bar
        /// Anywhere else in the window, or gone from it.
        case elsewhere
    }

    /// Where the pointer is. `distanceFromTop` is measured from the top of the window's content, which is the top of
    /// the screen in full screen; `topInset` is the room kept there for the menu bar or the notch, zero in a window.
    public static func pointer(distanceFromTop: CGFloat, topInset: CGFloat, overBar: Bool) -> Pointer {
        if overBar { return .bar }
        return (0..<(topInset + edgeHeight)).contains(distanceFromTop) ? .topEdge : .elsewhere
    }

    public private(set) var isShown = false
    private var pointer = Pointer.elsewhere
    private var restingSince: Instant?
    private var hideAt: Instant?
    private var menuOpen = false

    public init() {}

    /// When `update(at:)` has something to do, or nil while nothing is due.
    public var deadline: Instant? {
        if isShown { return hideAt }
        return restingSince.map { $0 + Self.revealDelay }
    }

    public mutating func pointerMoved(_ pointer: Pointer, at now: Instant) {
        let pointer = !isShown && pointer == .bar ? .elsewhere : pointer
        let previous = self.pointer
        self.pointer = pointer
        if isShown {
            if pointer != .elsewhere {
                hideAt = nil
            } else if previous != .elsewhere, !menuOpen {
                // Only leaving starts the countdown: moving about the picture does not keep the bar out.
                hideAt = now + Self.hideDelay
            }
        } else if pointer == .topEdge {
            if restingSince == nil { restingSince = now }
        } else {
            restingSince = nil
        }
        update(at: now)
    }

    /// A menu opened or closed. A menu opened from the bar keeps it out while it is open; another menu, such as the
    /// app's menu bar, opens with the pointer somewhere else and changes nothing.
    public mutating func menuTracking(_ open: Bool, at now: Instant) {
        guard isShown, menuOpen != open, !open || pointer == .bar else { return }
        menuOpen = open
        hideAt = open || pointer != .elsewhere ? nil : now + Self.hideDelay
    }

    public mutating func update(at now: Instant) {
        if isShown {
            if let hideAt, hideAt <= now { hide() }
        } else if pointer == .topEdge, let restingSince, restingSince + Self.revealDelay <= now {
            isShown = true
            self.restingSince = nil
            hideAt = nil
        }
    }

    /// Hides it at once, for a session that ended or a window going in or out of full screen.
    public mutating func hide() {
        self = Self()
    }
}
