import CoreGraphics
import Foundation
import Observation
import OSLog
import RemoteCore

/// One mode of a display as CoreGraphics reports it. `width` and `height` are in points.
public struct DisplayMode: Codable, Equatable, Sendable {
    public let id: Int32
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double

    public init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
    }

    public var isHiDPI: Bool { pixelWidth > width }

    /// How the display reports itself to capture once it runs this mode.
    func sharedDisplay(_ id: CGDirectDisplayID) -> SharedDisplayConfiguration {
        SharedDisplayConfiguration(id: id, logicalSize: CGSize(width: width, height: height),
                                   pixelSize: CGSize(width: pixelWidth, height: pixelHeight))
    }
}

/// Reads and switches a display's mode. The host app's adapter wraps CoreGraphics.
@MainActor public protocol DisplayModeControl: AnyObject {
    func currentMode(of display: CGDirectDisplayID) -> DisplayMode?
    /// The modes the display can show the desktop in, HiDPI ones included.
    func modes(of display: CGDirectDisplayID) -> [DisplayMode]
    /// Switches the mode only until the app exits, when macOS returns the display to the user's own setting.
    func setMode(_ mode: DisplayMode, of display: CGDirectDisplayID) -> Bool
}

/// Switches the shared display to a mode shaped like the controller's full screen for one session,
/// and puts the original mode back (DKS-269).
///
/// Before each switch the original mode is written to `recordURL`, so a host that crashed or was killed
/// restores it on its next launch. The mode is only put back while the display still runs the mode this
/// host chose: a mode someone changed by hand on the Mac mini stays. A restore macOS refuses stays pending
/// and is tried again when the next session starts or ends.
@MainActor @Observable public final class SessionDisplayModes {
    /// The largest shape difference that still fills the controller's screen, per the ticket.
    static let aspectTolerance = 0.03
    /// Modes this much closer in shape than the closest one count as equally close.
    static let aspectTieTolerance = 0.005
    /// A HiDPI mode narrower than this share of the controller's screen makes the host's interface too large.
    static let smallestSharpWidth = 0.75

    private struct Adjustment: Codable, Equatable {
        let display: CGDirectDisplayID
        let original: DisplayMode
        let applied: DisplayMode
    }

    @ObservationIgnored private let control: any DisplayModeControl
    @ObservationIgnored private let recordURL: URL
    @ObservationIgnored private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "display")
    private var adjustment: Adjustment?

    public init(control: any DisplayModeControl, recordURL: URL = SessionDisplayModes.standardRecordURL) {
        self.control = control
        self.recordURL = recordURL
    }

    public static var standardRecordURL: URL {
        URL.applicationSupportDirectory.appending(path: "com.dkeepersun.macdesktop.host")
            .appending(path: "DisplayModeRestore.json")
    }

    /// Whether the shared display runs a mode chosen for the current session.
    public var isAdjusted: Bool { adjustment != nil }

    /// Whether `display` still runs the mode this host chose, the same check a restore makes.
    func runsSessionMode(on display: CGDirectDisplayID) -> Bool {
        guard let adjustment, adjustment.display == display else { return false }
        return control.currentMode(of: display) == adjustment.applied
    }

    /// Discards the restore record once the Mac mini chooses a different mode.
    func discardOverriddenAdjustment(on display: CGDirectDisplayID) -> Bool {
        guard let adjustment, adjustment.display == display,
              let current = control.currentMode(of: display), current != adjustment.applied else { return false }
        self.adjustment = nil
        removeRecord()
        return true
    }

    /// Picks the mode for `screen` and switches to it. Returns the mode now in effect when it changed.
    func match(_ screen: ControllerScreen, on display: CGDirectDisplayID) -> (HostDisplayMatch, DisplayMode?) {
        guard let current = control.currentMode(of: display) else { return (HostDisplayMatch(.switchFailed), nil) }
        if adjustment == nil, let saved = savedRecord(), saved.display == display, saved.applied == current {
            // A restore that could not finish earlier still knows the user's own mode.
            adjustment = saved
        }
        // Never replace the record of another display that still waits for its mode back.
        if let adjustment, adjustment.display != display { return (HostDisplayMatch(.switchFailed), nil) }
        let original = adjustment?.original ?? current
        guard !Self.fits(original, screen) else {
            return (HostDisplayMatch(.alreadyMatching), restore()?.mode)
        }
        guard let chosen = Self.choose(for: screen, from: control.modes(of: display)) else {
            return (HostDisplayMatch(.noSuitableMode), restore()?.mode)
        }
        let switched = HostDisplayMatch(.switched, width: chosen.width, height: chosen.height, hiDPI: chosen.isHiDPI)
        if chosen == current { return (switched, nil) }

        let previous = adjustment
        let next = Adjustment(display: display, original: original, applied: chosen)
        // Record the original before touching the display, so a crash in between can still restore it.
        guard save(next) else { return (HostDisplayMatch(.switchFailed), nil) }
        guard control.setMode(chosen, of: display) else {
            logger.error("Display mode switch to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) failed")
            if let previous { _ = save(previous) } else { removeRecord() }
            return (HostDisplayMatch(.switchFailed), nil)
        }
        adjustment = next
        logger.notice("Display mode switched for the session to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) hiDPI=\(chosen.isHiDPI, privacy: .public) controllerScale=\(screen.scale, privacy: .public)")
        return (switched, chosen)
    }

    /// Puts the original mode back, including one a previous run or an earlier restore left behind.
    /// Returns the display and its mode when the display changed.
    func restore() -> (display: CGDirectDisplayID, mode: DisplayMode)? {
        guard let pending = adjustment ?? savedRecord() else { return nil }
        let outcome = restore(pending)
        // A refused restore stays pending: the next session start or end tries again, and the menu keeps saying so.
        adjustment = outcome == .failed ? pending : nil
        guard outcome == .restored else { return nil }
        return (pending.display, pending.original)
    }

    /// Restores a mode a previous run of the host switched and never put back.
    func restoreAfterRelaunch() {
        if FileManager.default.fileExists(atPath: recordURL.path(percentEncoded: false)) {
            logger.notice("Found a display mode left by a previous run")
        }
        _ = restore()
    }

    private enum RestoreOutcome: Equatable {
        case restored
        /// The display is gone. The record stays for when it comes back.
        case displayGone
        /// Someone else picked another mode, which stays.
        case changedElsewhere
        case failed
    }

    private func restore(_ adjustment: Adjustment) -> RestoreOutcome {
        guard let current = control.currentMode(of: adjustment.display) else {
            logger.notice("Shared display is gone; restoring its mode when it comes back")
            return .displayGone
        }
        guard current == adjustment.applied else {
            logger.notice("Display mode changed outside the session; leaving it")
            removeRecord()
            return .changedElsewhere
        }
        guard control.setMode(adjustment.original, of: adjustment.display) else {
            logger.error("Display mode restore failed; retrying at the next session, and macOS restores it when the host quits")
            return .failed
        }
        removeRecord()
        logger.notice("Display mode restored to \(adjustment.original.width, privacy: .public)×\(adjustment.original.height, privacy: .public)")
        return .restored
    }

    private func savedRecord() -> Adjustment? {
        guard let data = try? Data(contentsOf: recordURL) else { return nil }
        guard let record = try? JSONDecoder().decode(Adjustment.self, from: data) else {
            logger.error("Unreadable display mode record; removing it")
            removeRecord()
            return nil
        }
        return record
    }

    private static func aspectDifference(_ mode: DisplayMode, _ screen: ControllerScreen) -> Double {
        abs(Double(mode.width) / Double(mode.height) / (screen.width / screen.height) - 1)
    }

    private static func fits(_ mode: DisplayMode, _ screen: ControllerScreen) -> Bool {
        mode.width > 0 && mode.height > 0 && aspectDifference(mode, screen) <= aspectTolerance
    }

    /// Among modes within 3 % of the screen's shape, prefers HiDPI modes at least three quarters of the screen's
    /// width, then the closest shape, then the closest size in points, then the highest refresh rate.
    private static func choose(for screen: ControllerScreen, from modes: [DisplayMode]) -> DisplayMode? {
        let candidates = modes.filter { fits($0, screen) }
        let sharp = candidates.filter { $0.isHiDPI && Double($0.width) >= screen.width * smallestSharpWidth }
        let pool = sharp.isEmpty ? candidates : sharp
        guard let closestShape = pool.map({ aspectDifference($0, screen) }).min() else { return nil }
        let sizeDistance = { (mode: DisplayMode) in abs(log(Double(mode.width) / screen.width)) }
        return pool.filter { aspectDifference($0, screen) <= closestShape + aspectTieTolerance }.min { a, b in
            (sizeDistance(a), -a.refreshRate, -a.pixelWidth) < (sizeDistance(b), -b.refreshRate, -b.pixelWidth)
        }
    }

    private func save(_ adjustment: Adjustment) -> Bool {
        do {
            try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(adjustment).write(to: recordURL, options: .atomic)
            return true
        } catch {
            logger.error("Cannot record the display mode to restore: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func removeRecord() {
        try? FileManager.default.removeItem(at: recordURL)
    }
}
