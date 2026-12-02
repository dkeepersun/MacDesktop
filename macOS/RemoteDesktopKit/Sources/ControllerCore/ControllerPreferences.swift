import Foundation
import Observation
import RemoteCore

public enum SessionFullScreenMode: String, CaseIterable, Sendable {
    /// System full screen in its own Space.
    case separateSpace
    /// Covers the screen without leaving the current Space.
    case currentSpace
}

public enum SessionZoom: String, CaseIterable, Sendable {
    case fit, original

    public var title: String {
        switch self {
        case .fit: "适应窗口"
        case .original: "原始大小"
        }
    }
}

public enum SessionPanMode: String, CaseIterable, Sendable {
    case followsPointer, atEdges
}

public enum SessionScrollDirection: String, CaseIterable, Sendable {
    case followsSystem, reversed
}

/// Settings the session engine applies while a session runs.
public struct ControllerSessionSettings: Equatable, Sendable {
    public static let scrollSpeedRange: ClosedRange<Double> = 0.25...4

    public var reconnectsAutomatically: Bool
    public var preventsDisplaySleep: Bool
    public var pausesHiddenVideo: Bool
    public var sendsSystemShortcuts: Bool
    public var keyRemaps: [KeyRemap]
    public var scrollDirection: SessionScrollDirection
    /// Asks the host to switch its shared display to this screen's shape in full screen (DKS-269).
    /// Off by default because it changes the Mac mini's own display until the session ends.
    public var matchesHostResolutionInFullScreen: Bool
    public var scrollSpeed: Double {
        get { clampedScrollSpeed }
        set { clampedScrollSpeed = Self.clamp(newValue) }
    }
    private var clampedScrollSpeed: Double

    public init(
        reconnectsAutomatically: Bool = true, preventsDisplaySleep: Bool = false, pausesHiddenVideo: Bool = true,
        sendsSystemShortcuts: Bool = true, keyRemaps: [KeyRemap] = [],
        scrollDirection: SessionScrollDirection = .followsSystem, scrollSpeed: Double = 1,
        matchesHostResolutionInFullScreen: Bool = false
    ) {
        self.reconnectsAutomatically = reconnectsAutomatically
        self.preventsDisplaySleep = preventsDisplaySleep
        self.pausesHiddenVideo = pausesHiddenVideo
        self.sendsSystemShortcuts = sendsSystemShortcuts
        self.keyRemaps = keyRemaps
        self.scrollDirection = scrollDirection
        self.matchesHostResolutionInFullScreen = matchesHostResolutionInFullScreen
        clampedScrollSpeed = Self.clamp(scrollSpeed)
    }

    func adjusted(_ scroll: ScrollInput) -> ScrollInput {
        let factor = (scrollDirection == .reversed ? -1 : 1) * scrollSpeed
        return ScrollInput(deltaX: scroll.deltaX * factor, deltaY: scroll.deltaY * factor,
                           scrollPhase: scroll.scrollPhase, momentumPhase: scroll.momentumPhase)
    }

    private static func clamp(_ speed: Double) -> Double {
        speed.isFinite ? min(scrollSpeedRange.upperBound, max(scrollSpeedRange.lowerBound, speed)) : 1
    }
}

/// The controller's settings window values, each stored under its own `UserDefaults` key.
///
/// Settings that a session can also change (keyboard capture, clipboard sync, picture priority)
/// stay with `ControllerSessionEngine`.
@MainActor @Observable public final class ControllerPreferences {
    public enum Key {
        public static let fullScreenMode = "sessionFullScreenMode"
        public static let fullScreenHidesDock = "sessionFullScreenHidesDock"
        public static let fullScreenHidesMenuBar = "sessionFullScreenHidesMenuBar"
        public static let remembersSessionWindowFrame = "sessionRemembersWindowFrame"
        public static let defaultZoom = "sessionDefaultZoom"
        public static let originalSizePan = "sessionOriginalSizePan"
        public static let receivingFolder = "controllerReceivingFolderPath"
        public static let largeFileConfirmationBytes = "controllerLargeFileConfirmationBytes"
        public static let reconnectsAutomatically = "sessionReconnectsAutomatically"
        public static let preventsDisplaySleep = "sessionPreventsDisplaySleep"
        public static let pausesHiddenVideo = "sessionPausesHiddenVideo"
        public static let sendsSystemShortcuts = "sessionSendsSystemShortcuts"
        public static let keyRemaps = "sessionKeyRemaps"
        public static let scrollDirection = "sessionScrollDirection"
        public static let scrollSpeed = "sessionScrollSpeed"
        public static let matchesHostResolution = "sessionMatchesHostResolutionInFullScreen"
        /// For testing the TURN relay (DKS-595): `defaults write com.dkeepersun.macdesktop.controller ForceTURNRelay
        /// -bool YES` limits ICE to relayed candidates. Not in the settings window; see docs/testing.md.
        public static let forceTURNRelay = "ForceTURNRelay"
    }

    public static let defaultLargeFileConfirmationBytes = FileTransferConfiguration.defaultConfirmationThresholdBytes

    public var fullScreenMode: SessionFullScreenMode {
        didSet { save(fullScreenMode.rawValue, Key.fullScreenMode) }
    }
    public var fullScreenHidesDock: Bool {
        didSet { save(fullScreenHidesDock, Key.fullScreenHidesDock) }
    }
    public var fullScreenHidesMenuBar: Bool {
        didSet { save(fullScreenHidesMenuBar, Key.fullScreenHidesMenuBar) }
    }
    public var remembersSessionWindowFrame: Bool {
        didSet { save(remembersSessionWindowFrame, Key.remembersSessionWindowFrame) }
    }
    public var defaultZoom: SessionZoom {
        didSet { save(defaultZoom.rawValue, Key.defaultZoom) }
    }
    public var originalSizePan: SessionPanMode {
        didSet { save(originalSizePan.rawValue, Key.originalSizePan) }
    }
    /// `nil` uses the standard receiving folder.
    public var receivingFolder: URL? {
        didSet { save(receivingFolder?.path(percentEncoded: false), Key.receivingFolder) }
    }
    public var largeFileConfirmationBytes: Int {
        didSet { save(largeFileConfirmationBytes, Key.largeFileConfirmationBytes) }
    }
    public var session: ControllerSessionSettings {
        didSet { saveSession(from: oldValue) }
    }
    @ObservationIgnored public var onChange: (() -> Void)?

    /// Whether the next session's ICE uses only the TURN relay (`ForceTURNRelay`, DKS-595). Read afresh each time, so
    /// a `defaults write` takes effect with the next session.
    public var forcesTURNRelay: Bool { defaults.bool(forKey: Key.forceTURNRelay) }

    /// The test switches the diagnostics export records with the app's details (DKS-595).
    public var diagnosticLines: [String] {
        ["\(Key.forceTURNRelay)：" + (forcesTURNRelay ? "开（ICE 只走 TURN 中继）" : "关")]
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func flag(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
        func choice<T: RawRepresentable<String>>(_ key: String, _ fallback: T) -> T {
            defaults.string(forKey: key).flatMap { T(rawValue: $0) } ?? fallback
        }
        fullScreenMode = choice(Key.fullScreenMode, .separateSpace)
        fullScreenHidesDock = flag(Key.fullScreenHidesDock, false)
        fullScreenHidesMenuBar = flag(Key.fullScreenHidesMenuBar, false)
        remembersSessionWindowFrame = flag(Key.remembersSessionWindowFrame, true)
        defaultZoom = choice(Key.defaultZoom, .fit)
        originalSizePan = choice(Key.originalSizePan, .atEdges)
        receivingFolder = defaults.string(forKey: Key.receivingFolder).flatMap {
            $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
        }
        let threshold = (defaults.object(forKey: Key.largeFileConfirmationBytes) as? NSNumber)?.intValue
        largeFileConfirmationBytes = threshold.flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultLargeFileConfirmationBytes
        let remaps = defaults.data(forKey: Key.keyRemaps).flatMap { try? JSONDecoder().decode([KeyRemap].self, from: $0) }
        session = ControllerSessionSettings(
            reconnectsAutomatically: flag(Key.reconnectsAutomatically, true),
            preventsDisplaySleep: flag(Key.preventsDisplaySleep, false),
            pausesHiddenVideo: flag(Key.pausesHiddenVideo, true),
            sendsSystemShortcuts: flag(Key.sendsSystemShortcuts, true),
            keyRemaps: remaps ?? [],
            scrollDirection: choice(Key.scrollDirection, .followsSystem),
            scrollSpeed: (defaults.object(forKey: Key.scrollSpeed) as? NSNumber)?.doubleValue ?? 1,
            matchesHostResolutionInFullScreen: flag(Key.matchesHostResolution, false)
        )
    }

    private func save(_ value: Any?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        onChange?()
    }

    private func saveSession(from previous: ControllerSessionSettings) {
        let values: [(String, Any, Bool)] = [
            (Key.reconnectsAutomatically, session.reconnectsAutomatically,
             session.reconnectsAutomatically != previous.reconnectsAutomatically),
            (Key.preventsDisplaySleep, session.preventsDisplaySleep,
             session.preventsDisplaySleep != previous.preventsDisplaySleep),
            (Key.pausesHiddenVideo, session.pausesHiddenVideo, session.pausesHiddenVideo != previous.pausesHiddenVideo),
            (Key.sendsSystemShortcuts, session.sendsSystemShortcuts,
             session.sendsSystemShortcuts != previous.sendsSystemShortcuts),
            (Key.keyRemaps, (try? JSONEncoder().encode(session.keyRemaps)) ?? Data("[]".utf8),
             session.keyRemaps != previous.keyRemaps),
            (Key.scrollDirection, session.scrollDirection.rawValue, session.scrollDirection != previous.scrollDirection),
            (Key.scrollSpeed, session.scrollSpeed, session.scrollSpeed != previous.scrollSpeed),
            (Key.matchesHostResolution, session.matchesHostResolutionInFullScreen,
             session.matchesHostResolutionInFullScreen != previous.matchesHostResolutionInFullScreen),
        ]
        for (key, value, changed) in values where changed { defaults.set(value, forKey: key) }
        onChange?()
    }
}
