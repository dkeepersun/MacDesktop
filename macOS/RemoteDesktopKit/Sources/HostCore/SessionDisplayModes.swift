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
/// Before a switch, the host saves a restore record for that display. At launch and at session boundaries,
/// it restores the displays still running their temporary modes. Disconnected displays and failed restores
/// stay pending, and modes chosen by hand on the Mac mini stay in place.
@MainActor @Observable public final class SessionDisplayModes {
    /// The largest shape difference that still fills the controller's screen, per the ticket.
    static let aspectTolerance = 0.03
    /// Modes this much closer in shape than the closest one count as equally close.
    static let aspectTieTolerance = 0.005
    /// A HiDPI mode narrower than this share of the controller's screen makes the host's interface too large.
    static let smallestSharpWidth = 0.75

    private struct Adjustment: Codable {
        let display: CGDirectDisplayID
        let original: DisplayMode
        let applied: DisplayMode
    }

    @ObservationIgnored private let control: any DisplayModeControl
    @ObservationIgnored private let recordURL: URL
    @ObservationIgnored private var sessionAdjustedDisplays: Set<CGDirectDisplayID> = []
    private static let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "display")
    private var adjustments: [CGDirectDisplayID: Adjustment]

    public init(control: any DisplayModeControl, recordURL: URL = SessionDisplayModes.standardRecordURL) {
        self.control = control
        self.recordURL = recordURL
        self.adjustments = Self.savedAdjustments(at: recordURL)
    }

    public static var standardRecordURL: URL {
        URL.applicationSupportDirectory.appending(path: "com.dkeepersun.macdesktop.host")
            .appending(path: "DisplayModeRestore.json")
    }

    /// Whether an online display still runs a mode chosen for a session.
    public var isAdjusted: Bool {
        adjustments.values.contains { control.currentMode(of: $0.display) == $0.applied }
    }

    /// Whether `display` still runs a mode adopted by the current session.
    func runsSessionMode(on display: CGDirectDisplayID) -> Bool {
        guard sessionAdjustedDisplays.contains(display), let adjustment = adjustments[display] else { return false }
        return control.currentMode(of: display) == adjustment.applied
    }

    /// Picks the mode for `screen` and switches to it. Returns the mode now in effect when it changed.
    func match(_ screen: ControllerScreen, on display: CGDirectDisplayID) -> (HostDisplayMatch, DisplayMode?) {
        guard let current = control.currentMode(of: display) else { return (HostDisplayMatch(.switchFailed), nil) }
        let original = adjustments[display].flatMap { $0.applied == current ? $0.original : nil } ?? current
        guard !Self.fits(original, screen) else {
            return (HostDisplayMatch(.alreadyMatching), restore(on: display))
        }
        guard let chosen = Self.choose(for: screen, from: control.modes(of: display)) else {
            return (HostDisplayMatch(.noSuitableMode), restore(on: display))
        }
        let switched = HostDisplayMatch(.switched, width: chosen.width, height: chosen.height, hiDPI: chosen.isHiDPI)
        if chosen == current {
            sessionAdjustedDisplays.insert(display)
            return (switched, nil)
        }

        var next = adjustments
        next[display] = Adjustment(display: display, original: original, applied: chosen)
        // Record the original before touching the display, so a crash in between can still restore it.
        guard save(next) else { return (HostDisplayMatch(.switchFailed), nil) }
        guard control.setMode(chosen, of: display) else {
            Self.logger.error("Display mode switch to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) failed")
            _ = save(adjustments)
            return (HostDisplayMatch(.switchFailed), nil)
        }
        adjustments = next
        sessionAdjustedDisplays.insert(display)
        Self.logger.notice("Display mode switched for the session to \(chosen.width, privacy: .public)×\(chosen.height, privacy: .public) hiDPI=\(chosen.isHiDPI, privacy: .public) controllerScale=\(screen.scale, privacy: .public)")
        return (switched, chosen)
    }

    /// Retries all pending restores at host launch and session boundaries.
    func restoreAll() {
        for display in adjustments.keys {
            _ = restore(on: display)
        }
        sessionAdjustedDisplays.removeAll()
    }

    /// Restores the modes used by this session when matching ends, reporting any change to the shared display.
    func restoreSessionModes(sharing sharedDisplay: CGDirectDisplayID) -> DisplayMode? {
        var sharedMode: DisplayMode?
        for display in sessionAdjustedDisplays {
            let restored = restore(on: display)
            if display == sharedDisplay { sharedMode = restored }
        }
        return sharedMode
    }

    private func restore(on display: CGDirectDisplayID) -> DisplayMode? {
        guard let adjustment = adjustments[display] else { return nil }
        guard let current = control.currentMode(of: display) else {
            Self.logger.notice("Keeping the restore record for offline display \(display, privacy: .public)")
            return nil
        }
        let stillAdjusted = current == adjustment.applied
        if stillAdjusted {
            guard control.setMode(adjustment.original, of: display) else {
                Self.logger.error("Will retry the failed mode restore for display \(display, privacy: .public)")
                return nil
            }
            Self.logger.notice("Display mode restored to \(adjustment.original.width, privacy: .public)×\(adjustment.original.height, privacy: .public)")
        } else {
            Self.logger.notice("Keeping the display mode chosen outside the session")
        }
        adjustments.removeValue(forKey: display)
        sessionAdjustedDisplays.remove(display)
        _ = save(adjustments)
        return stillAdjusted ? adjustment.original : nil
    }

    private static func savedAdjustments(at recordURL: URL) -> [CGDirectDisplayID: Adjustment] {
        guard let data = try? Data(contentsOf: recordURL) else { return [:] }
        let decoder = JSONDecoder()
        if let records = try? decoder.decode([Adjustment].self, from: data) {
            return records.reduce(into: [:]) { $0[$1.display] = $1 }
        }
        // Older hosts saved a single record at the same path.
        if let legacy = try? decoder.decode(Adjustment.self, from: data) {
            return [legacy.display: legacy]
        }
        logger.error("Removing unreadable display mode restore records")
        try? FileManager.default.removeItem(at: recordURL)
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
        do {
            if records.isEmpty {
                try FileManager.default.removeItem(at: recordURL)
            } else {
                try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try JSONEncoder().encode(Array(records.values)).write(to: recordURL, options: .atomic)
            }
            return true
        } catch CocoaError.fileNoSuchFile where records.isEmpty {
            return true
        } catch {
            Self.logger.error("Cannot save display mode restore records: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
