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
    private var adjustments: [CGDirectDisplayID: Adjustment] = [:]

    public init(control: any DisplayModeControl, recordURL: URL = SessionDisplayModes.standardRecordURL) {
        self.control = control
        self.recordURL = recordURL
    }

    public static var standardRecordURL: URL {
        URL.applicationSupportDirectory.appending(path: "com.dkeepersun.macdesktop.host")
            .appending(path: "DisplayModeRestore.json")
    }

    /// Whether a display still runs a mode chosen for a session.
    public var isAdjusted: Bool { hasAdjustedDisplay(excluding: nil) }

    func hasAdjustedDisplay(excluding overriddenDisplay: CGDirectDisplayID?) -> Bool {
        adjustments.keys.contains { $0 != overriddenDisplay && runsSessionMode(on: $0) }
    }

    /// Whether `display` still runs the mode this host chose, the same check a restore makes.
    func runsSessionMode(on display: CGDirectDisplayID) -> Bool {
        guard let adjustment = adjustments[display] else { return false }
        return control.currentMode(of: display) == adjustment.applied
    }

    /// Picks the mode for `screen` and switches to it. Returns the mode now in effect when it changed.
    func match(
        _ screen: ControllerScreen, on display: CGDirectDisplayID, replacingSharedDisplay: Bool = false
    ) -> (HostDisplayMatch, DisplayMode?) {
        guard let current = control.currentMode(of: display) else { return (HostDisplayMatch(.switchFailed), nil) }
        if replacingSharedDisplay, let adjustment = adjustments[display], current != adjustment.applied {
            discardAdjustment(on: display)
        }
        let original = adjustments[display]?.original ?? current
        guard !Self.fits(original, screen) else {
            let restored = restore(on: display)
            let result: HostDisplayMatch.Result = restored != nil || Self.fits(current, screen)
                ? .alreadyMatching : .switchFailed
            return (HostDisplayMatch(result), restored)
        }
        guard let chosen = Self.choose(for: screen, from: control.modes(of: display)) else {
            return (HostDisplayMatch(.noSuitableMode), restore(on: display))
        }
        let switched = HostDisplayMatch(.switched, width: chosen.width, height: chosen.height, hiDPI: chosen.isHiDPI)
        if chosen == current { return (switched, nil) }

        var next = adjustments
        next[display] = Adjustment(display: display, original: original, applied: chosen)
        // Record the original before touching the display, so a crash in between can still restore it.
        guard save(next) else { return (HostDisplayMatch(.switchFailed), nil) }
        guard control.setMode(chosen, of: display) else {
            logger.error("Display mode switch to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) failed")
            _ = save(adjustments)
            return (HostDisplayMatch(.switchFailed), nil)
        }
        adjustments = next
        logger.notice("Display mode switched for the session to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) hiDPI=\(chosen.isHiDPI, privacy: .public) controllerScale=\(screen.scale, privacy: .public)")
        return (switched, chosen)
    }

    /// Restores connected displays. Unavailable or refused restores stay pending.
    func restore() {
        for display in adjustments.keys {
            _ = restore(on: display)
        }
    }

    /// Restores a mode a previous run of the host switched and never put back.
    func restoreAfterRelaunch() {
        if FileManager.default.fileExists(atPath: recordURL.path(percentEncoded: false)) {
            logger.notice("Found a display mode left by a previous run")
        }
        adjustments = savedAdjustments()
        restore()
    }

    /// Puts one display's original mode back if it still runs the session's mode.
    func restore(on display: CGDirectDisplayID) -> DisplayMode? {
        guard let adjustment = adjustments[display] else { return nil }
        guard let current = control.currentMode(of: display) else {
            logger.notice("Shared display is gone; restoring its mode when it comes back")
            return nil
        }

        let restored: DisplayMode?
        if current == adjustment.applied {
            guard control.setMode(adjustment.original, of: display) else {
                logger.error("Display mode restore failed; retrying at the next session, and macOS restores it when the host quits")
                return nil
            }
            logger.notice("Display mode restored to \(adjustment.original.width, privacy: .public)×\(adjustment.original.height, privacy: .public)")
            restored = adjustment.original
        } else {
            logger.notice("Display mode changed outside the session; leaving it")
            restored = nil
        }
        discardAdjustment(on: display)
        return restored
    }

    private func discardAdjustment(on display: CGDirectDisplayID) {
        adjustments.removeValue(forKey: display)
        _ = save(adjustments)
    }

    private func savedAdjustments() -> [CGDirectDisplayID: Adjustment] {
        guard let data = try? Data(contentsOf: recordURL) else { return [:] }
        let decoder = JSONDecoder()
        if let record = try? decoder.decode(Adjustment.self, from: data) {
            return [record.display: record]
        }
        if let records = try? decoder.decode([Adjustment].self, from: data) {
            return Dictionary(records.map { ($0.display, $0) }, uniquingKeysWith: { _, latest in latest })
        }
        logger.error("Unreadable display mode record; removing it")
        removeRecord()
        return [:]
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

    private func save(_ records: [CGDirectDisplayID: Adjustment]) -> Bool {
        guard !records.isEmpty else {
            removeRecord()
            return true
        }
        do {
            try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            // Keep the original file format while there is only one display to restore.
            let data: Data
            if records.count == 1, let record = records.values.first {
                data = try encoder.encode(record)
            } else {
                data = try encoder.encode(records.values.sorted { $0.display < $1.display })
            }
            try data.write(to: recordURL, options: .atomic)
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
