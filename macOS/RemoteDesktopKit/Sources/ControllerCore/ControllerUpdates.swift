import Observation

/// The part of Sparkle the controller uses (DKS-503). The app wraps `SPUStandardUpdaterController` in it, so
/// ControllerCore does not depend on Sparkle and tests use a fake.
@MainActor public protocol ControllerUpdater: AnyObject {
    /// Starts Sparkle's scheduled background checks and downloads. From then on Sparkle's delegate questions go to
    /// `delegate`, and the adapter keeps `delegate.updaterCanCheck` current.
    func start(delegate: ControllerUpdates)
    /// Checks now and shows Sparkle's standard window.
    func checkForUpdates()
}

/// When the controller updates itself (DKS-503). Sparkle downloads updates in the background and installs them
/// as the controller quits, so a session is never interrupted. Only when the user picks「安装并重新启动」does
/// Sparkle quit the controller itself; during a session that waits until the session ends, and quitting first
/// leaves the update to the quit.
@MainActor @Observable public final class ControllerUpdates {
    public static let unconfiguredReason = "这个版本没有配置更新"

    @ObservationIgnored private let updater: any ControllerUpdater
    @ObservationIgnored private let inSession: @MainActor () -> Bool
    private let isConfigured: Bool
    private var started = false
    @ObservationIgnored private var postponedRelaunch: (() -> Void)?
    @ObservationIgnored private var terminating = false

    /// Whether Sparkle can start a check now: false until it started and while a check runs.
    public var updaterCanCheck = false
    /// Whether「检查更新…」is enabled.
    public var canCheckForUpdates: Bool { started && updaterCanCheck }
    /// Why「检查更新…」can never be used in this build; nil when it can.
    public var unavailableReason: String? { isConfigured ? nil : Self.unconfiguredReason }
    /// Whether Sparkle's standard window may show an update that a scheduled check found. During a session it
    /// stays hidden: the update still installs as the controller quits, and「检查更新…」still shows it.
    public var showsScheduledUpdate: Bool { !inSession() }

    /// `publicKey` is the build's `SUPublicEDKey`. Without it Sparkle cannot verify an update, so the updater never
    /// starts. `inSession` must read observable state, like `ControllerSessionEngine.state.active`.
    public init(publicKey: String?, updater: any ControllerUpdater, inSession: @escaping @MainActor () -> Bool) {
        isConfigured = !(publicKey ?? "").allSatisfy(\.isWhitespace)
        self.updater = updater
        self.inSession = inSession
    }

    public func start() {
        guard isConfigured, !started else { return }
        started = true
        updater.start(delegate: self)
    }

    public func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    /// Sparkle asks this before it quits the controller to install an update and relaunch. Returns true when
    /// Sparkle must wait for `relaunch`, which runs once no session is left. While the controller is already
    /// quitting, `relaunch` never runs and the update installs after the quit.
    public func postponesRelaunch(until relaunch: @escaping () -> Void) -> Bool {
        if terminating { return true }
        guard inSession() else { return false }
        postponedRelaunch = relaunch
        relaunchOnceSessionEnds()
        return true
    }

    /// The controller is quitting and ends its session on the way out (DKS-213). A postponed relaunch must not
    /// start then: Sparkle installs the downloaded update after the controller quits, without relaunching it.
    public func prepareToTerminate() {
        terminating = true
        postponedRelaunch = nil
    }

    private func relaunchOnceSessionEnds() {
        withObservationTracking {
            _ = inSession()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.postponedRelaunch != nil else { return }
                guard !self.inSession() else { return self.relaunchOnceSessionEnds() }
                let relaunch = self.postponedRelaunch
                self.postponedRelaunch = nil
                relaunch?()
            }
        }
    }
}
