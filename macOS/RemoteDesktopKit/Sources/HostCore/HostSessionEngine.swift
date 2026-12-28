import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import Observation
import OSLog
import RemoteCore
import Synchronization

private final class SessionVideoSink: SharedDisplayVideoSink {
    private let destination: Mutex<(any SharedDisplayVideoSink)?>

    init(_ destination: any SharedDisplayVideoSink) {
        self.destination = Mutex(destination)
    }

    var confirmsRefinementDelivery: Bool {
        destination.withLock { $0 }?.confirmsRefinementDelivery == true
    }

    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool {
        // An admitted frame can finish without holding up session teardown.
        let sink = destination.withLock { $0 }
        return sink?.capture(buffer, timestampNanoseconds: timestampNanoseconds, options: options) ?? false
    }

    func stopAcceptingFrames() {
        destination.withLock { $0 = nil }
    }
}

public enum DisplayCaptureError: Error {
    case screenRecordingDenied
    case mainDisplayUnavailable
}

public enum HostSessionState: Equatable, Sendable {
    case idle, connecting, direct, relay
    case inputChannelClosed(installationID: String?)
    case disconnected(DisconnectReason)

    public var active: Bool {
        switch self {
        case .connecting, .direct, .relay, .inputChannelClosed: true
        case .idle, .disconnected: false
        }
    }

    public var label: String {
        switch self {
        case .idle: SessionState.idle.label
        case .connecting: SessionState.connecting.label
        case .direct: SessionState.direct.label
        case .relay: SessionState.relay.label
        case .inputChannelClosed: "暂时不能操作这台 Mac"
        case .disconnected(let reason): Self.endedLabel(reason)
        }
    }

    /// How the host says a session ended (DKS-541). `SessionState` names the Mac mini, where the host itself runs.
    static func endedLabel(_ reason: DisconnectReason) -> String {
        switch reason {
        case .hostDisconnected, .hostEndedSession, .hostUpdating: "会话已结束"
        default: SessionState.disconnected(reason).label
        }
    }
}

@MainActor public protocol DisplayCapture: AnyObject {
    var displayBounds: CGRect? { get }
    var mainDisplay: SharedDisplayConfiguration? { get }
    var frameCounts: CaptureFrameCounts { get }
    var onDisplayConfigurationChange: (@MainActor () -> Void)? { get set }
    /// Called when the system stops a running capture stream, not when `stop()` does.
    var onCaptureStopped: (@MainActor (any Error) -> Void)? { get set }
    func checkScreenRecording() async throws
    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws
    func refreshStaticFrame()
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public enum ReleaseRetryPhase: Sendable {
        case short
        case background
    }

    private struct MouseRelease {
        let eventID: UInt64
        let button: MouseButton
        let clickCount: Int
        let point: CGPoint
        let flags: CGEventFlags
    }

    private enum ReleaseRetryMode: Equatable {
        case mouseReleases
        case allInput
    }

    private enum InputReleaseRetry {
        case background(mode: ReleaseRetryMode, task: Task<Void, Never>)
        case awaitingReplacementRelease(mode: ReleaseRetryMode)

        var mode: ReleaseRetryMode {
            switch self {
            case let .background(mode, _), let .awaitingReplacementRelease(mode): mode
            }
        }
    }

    private enum ReleaseEchoCompletion {
        case keyUp(PhysicalKey)
        case releaseAll
    }

    private struct DisplaySwitch {
        /// A display change made on the Mac mini, shown on the controller while the host switches to it.
        var change: HostDisplayChange?
        /// Waits from the start of the capture at the latest configuration before mouse presses go through again.
        var settle: Task<Void, Never>?
    }

    private struct SessionTiming {
        let startedAt: ContinuousClock.Instant
        private var pausedAt: ContinuousClock.Instant?
        private var pausedDuration: Duration = .zero

        init(startedAt: ContinuousClock.Instant) {
            self.startedAt = startedAt
            pausedAt = startedAt
        }

        mutating func update(isConnected: Bool, at now: ContinuousClock.Instant) {
            if !isConnected {
                pausedAt = pausedAt ?? now
            } else if let pausedAt {
                pausedDuration += pausedAt.duration(to: now)
                self.pausedAt = nil
            }
        }

        func elapsed(at now: ContinuousClock.Instant) -> Duration {
            max(.zero, startedAt.duration(to: pausedAt ?? now) - pausedDuration)
        }
    }

    private static let inputQueueLimit = 256
    private static let inputResultQueueLimit = 256
    private static let interruptedSessionMenuDuration: Duration = .seconds(60)
    /// Keyboard or mouse input on the Mac mini in this window shows the host as used (DKS-276).
    private static let localUseWindow: TimeInterval = 120
    /// An input posted for a controller can reach the system's idle time a little after the host posted it.
    private static let remoteInputTolerance: Duration = .seconds(1)
    private static let firstFrameTimeout: Duration = .seconds(2)
    private static let firstCaptureRetryDelay: Duration = .seconds(2)
    private static let longestCaptureRetryDelay: Duration = .seconds(30)
    /// After capture restarts for a new display configuration, covers the first new frame's encoding and its trip
    /// to the controller, a large key frame on a slow link included.
    private static let displaySwitchSettleTime: Duration = .seconds(1)

    public private(set) var state = HostSessionState.idle {
        didSet {
            guard state.active != oldValue.active else { return }
            if !state.active {
                lastSessionActivityAt = now()
                thumbnails?.sessionEnded()
            }
            reportStatus()
        }
    }
    /// When a session request last arrived, refused ones included, or a session last ended (DKS-504).
    @ObservationIgnored private(set) var lastSessionActivityAt: ContinuousClock.Instant?
    /// The host is about to install an update (DKS-504): it reports `updating` and refuses every session request
    /// with `hostUpdating` (DKS-595), which the controller shows as the update.
    @ObservationIgnored var isUpdating = false {
        didSet { if isUpdating != oldValue { reportStatus() } }
    }
    public private(set) var controllerName: String?
    private var controllerInstallationID: String?
    private var interruptedController: (
        installationID: String, menuDisconnectExpiresAt: ContinuousClock.Instant, timing: SessionTiming?
    )?
    /// The interrupted session's time, which the session replacing it continues once its input channel opens.
    @ObservationIgnored private var replacedSessionTiming: SessionTiming?
    private var recentlyDisconnectedControllers: [String: ContinuousClock.Instant] = [:]
    private var sessionTiming: SessionTiming?
    private var pendingSessionEnd: SessionResume?
    private struct SavedTimeoutReport: Codable {
        let resume: SessionResume
        let credentialFingerprint: Data?
    }
    private let timeoutReportFile: URL?
    @ObservationIgnored private var pendingTimeoutReport: SavedTimeoutReport?
    @ObservationIgnored private var registrationFingerprint: Data?
    @ObservationIgnored private var timedOutControllerID: String?
    private var sessionAwaitingEndReasonID: String?
    private var selectedSessionPath: ICEConnectionPath?
    /// The network round trip of the session's selected candidate pair, as the host's own WebRTC statistics measure it
    /// every 5 seconds, for the menu (DKS-512). `nil` until the first sample.
    private var sessionRoundTripMilliseconds: Double?
    private var inputChannelReady = false
    /// Why the shared display is not being captured while the session continues; nil while capture works.
    public private(set) var captureInterruption: HostCaptureInterruption?
    /// Set from a change of the shared display until the new picture has had time to reach the controller.
    @ObservationIgnored private var displaySwitch: DisplaySwitch?
    /// Mouse presses are refused meanwhile, so a click on the old picture does not land on the new layout.
    package var isSwitchingDisplay: Bool { displaySwitch != nil }
    public var menuIcon: HostMenuIcon {
        state.active && captureInterruption != nil ? .error : state.menuIcon
    }
    public var canDisconnectSession: Bool {
        state.active || interruptedController.map { now() < $0.menuDisconnectExpiresAt } == true
    }
    public var menuDisconnectControllerInstallationID: String? {
        controllerInstallationID ?? interruptedController?.installationID
    }
    public private(set) var permissions: HostPermissions
    private var notificationAuthorization: HostNotificationAuthorization?
    public var notificationPermissionAction: HostNotificationPermissionAction? { notificationAuthorization?.action }
    public var notificationPermissionStatus: PermissionStatus {
        guard notificationAuthorization != nil else { return .checking }
        return notificationPermissionAction == nil ? .enabled : .disabled
    }
    private var requestedScreenRecording = false
    public var screenRecordingActions: [PermissionAction] {
        switch permissions.screenRecording {
        case .missing: requestedScreenRecording ? [.authorize, .restart] : [.authorize]
        case .needsRestart: [.restart]
        case .checking, .available: []
        }
    }
    private var accessibilityRecovery = AccessibilityRecovery.initial
    public var accessibilityResetInProgress: Bool { accessibilityRecovery == .resetting }
    public var accessibilityResetResult: AccessibilityResetResult? { accessibilityRecovery.result }
    public var accessibilityActions: [PermissionAction] {
        accessibilityRecovery.actions(granted: permissions.accessibility)
    }
    private let power: (any HostPowerManagement)?
    private let screenLock: (any HostScreenLock)?
    private let sleepBeforeFrameCheck: @MainActor (Duration) async throws -> Void
    private let sleepWhileDisplaySwitches: @MainActor (Duration) async throws -> Void
    private let notifications: (any HostNotificationAccess)?
    @ObservationIgnored private var notificationDelivery: Task<Void, Never>?
    @ObservationIgnored private var notificationPermissionCheck: Task<Void, Never>?
    private let access: any HostPermissionAccess
    private let logger: Logger
    private let diagnosticDebugLog: RollingDebugLog?
    private var sessionDiagnosticsLines: [String]?
    public var sessionDiagnosticsText: String? { sessionDiagnosticsLines?.joined(separator: "\n") }
    private let permissionLogger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "permissions")
    /// Diagnostics exports and `scripts/soak.sh` read the reason codes from here (DKS-273).
    private let sessionLogger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "session")
    private let logInjectionResult: @MainActor (OSLogType, UInt64, String) -> Void
    private let logVideoDiagnostics: @MainActor (String) -> Void
    private let logSessionEnd: @MainActor (String) -> Void
    private let makeCapture: () -> any DisplayCapture
    private let permissionProbe: any DisplayCapture
    private let cursorSource: (any CursorSource)?
    public let transferPresentation: TransferPresentation
    private let clipboard: (any Clipboard)?
    private let fileTransfers: FileTransferConfiguration?
    private let revealDroppedFiles: @MainActor ([URL]) -> Void
    private let transferSleep: TransferSleep
    private let makePeer: MakeHostPeer
    private let videoConfiguration = SharedDisplayVideoConfiguration.lan
    private let send: SendSignalingMessage
    private let postMouse: @MainActor (PostedMouseEvent) -> Bool
    private let postKey: @MainActor (PostedKeyEvent) -> Bool
    private let postScroll: @MainActor (PostedScrollEvent) -> Bool
    /// When the host last posted a controller's input. macOS counts it as input on the Mac mini too.
    @ObservationIgnored private var lastRemoteInputAt: ContinuousClock.Instant?
    /// Sends the screen thumbnail for the controllers' host cards (DKS-515); only a host given a way to take one does.
    @ObservationIgnored private var thumbnails: HostThumbnailReporter?
    /// The setting 「向控制端显示屏幕缩略图」, on by default; false for a host that cannot take thumbnails.
    public private(set) var showsThumbnails = false
    /// The setting 「也给分享码使用者看缩略图」, off by default (DKS-515 人工裁定).
    public private(set) var showsThumbnailsToShareCodeUsers = false
    /// Reads how long ago the Mac mini's keyboard or mouse was used. Only a host given it reports its state.
    private let secondsSinceLocalInput: (@MainActor () -> TimeInterval)?
    /// The signaling connection the host has registered on, which its state reports go to (DKS-276), and what
    /// it last reported there: nil while it reports nothing.
    @ObservationIgnored private var statusReports: (
        connection: any SignalingConnection, reported: [HostStatus]?, last: Task<Void, Never>?
    )?
    private let sleepBeforeReleaseRetry: @MainActor (ReleaseRetryPhase, Duration) async -> Void
    private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var goServiceOutage: (
        warningAt: ContinuousClock.Instant, deadline: ContinuousClock.Instant, timer: Task<Void, Never>
    )?
    @ObservationIgnored private var sentGoServiceWarning = false
    @ObservationIgnored var sleepUntilGoServiceOutageDeadline: @MainActor (ContinuousClock.Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }
    private var capture: (any DisplayCapture)?
    @ObservationIgnored private var captureSink: SessionVideoSink?
    /// The display the session shares, as capture reports it. Only a mode switch for the session changes it.
    @ObservationIgnored private var sharedDisplay: SharedDisplayConfiguration?
    private let displayModes: SessionDisplayModes?
    /// The controller's full screen the shared display was last matched to.
    @ObservationIgnored private var matchedScreen: ControllerScreen?
    /// What the host did with the controller's request to match its full screen, for the statistics.
    public private(set) var displayMatch: HostDisplayMatch?
    private var session: SignalingSession?
    @ObservationIgnored private var videoSampling: HostVideoSampling?
    @ObservationIgnored private var videoSamplingTask: Task<Void, Never>?
    private var admission: (id: String, task: Task<Void, Error>)?
    private var inputTask: Task<Void, Never>?
    private var inputOpen = false
    private var queuedInput: ArraySlice<InputMessage> = []
    private var lastInputID: UInt64?
    private var lastHoverID: UInt64?
    private var pendingInputResults: [InputMessage] = []
    @ObservationIgnored private var pendingVideoDiagnostics: HostVideoDiagnostics?
    @ObservationIgnored private var pendingCaptureStatus: HostCaptureStatus?
    @ObservationIgnored private var inputTiming = HostInputTimingWindow()
    private var inputSendRetry: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var sessionCleanup: Task<Void, Never>?
    private var pressed: [(button: MouseButton, clickCount: Int)] = []
    private var pressedKeys: [PhysicalKey] = []
    private var pendingMouseReleases: [MouseRelease] = []
    private var inputReleaseRetry: InputReleaseRetry?
    private var deferredReleaseEchoes: ArraySlice<(eventID: UInt64, completion: ReleaseEchoCompletion)> = []
    private var lastPoint = CGPoint.zero
    private var highestPostedMouseEventID: UInt64?
    private var scrollRemainder = SIMD2<Double>.zero
    private var permissionChecksStarted = false
    @ObservationIgnored private var permissionMonitor: Task<Void, Never>?
    @ObservationIgnored private var isShuttingDown = false
    @ObservationIgnored private var screenCheck: Task<Void, Never>?
    @ObservationIgnored private var screenCheckGeneration: UInt64 = 0
    @ObservationIgnored private var captureCheckGeneration: UInt64?
    @ObservationIgnored private var captureStartup: Task<Void, Error>?
    /// Set once the session's own capture startup finished; from then on capture pauses instead of ending the session.
    @ObservationIgnored private var captureEstablished = false
    /// Set while capture is not running; the reason shows once nothing currently blocks capture.
    @ObservationIgnored private var captureStopped: HostCaptureInterruption?
    @ObservationIgnored private var captureNoFrames = false
    /// After the stream fails, restarts back off so a pending system prompt is not hit every two seconds.
    @ObservationIgnored private var captureRetry: (at: ContinuousClock.Instant, delay: Duration)?
    @ObservationIgnored private var deliveredFramesAtStart: UInt64 = 0
    @ObservationIgnored private var captureOperation: (id: UInt64, task: Task<Void, Never>)?
    @ObservationIgnored private var lastCaptureOperationID: UInt64 = 0
    @ObservationIgnored private var firstFrameCheck: Task<Void, Never>?
    @ObservationIgnored private var permissionWait: (
        sessionID: String, updates: AsyncStream<Void>.Continuation
    )?

    public init(
        makeCapture: @escaping () -> any DisplayCapture, permissionProbe: any DisplayCapture,
        power: (any HostPowerManagement)? = nil,
        notifications: (any HostNotificationAccess)? = nil,
        access: any HostPermissionAccess,
        startsPermissionChecks: Bool = true,
        displayModes: SessionDisplayModes? = nil,
        screenLock: (any HostScreenLock)? = nil,
        secondsSinceLocalInput: (@MainActor () -> TimeInterval)? = nil,
        thumbnails: HostThumbnailing? = nil,
        sleepBeforeFrameCheck: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sleepWhileDisplaySwitches: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        inject: (@MainActor (PostedMouseEvent) -> Bool)? = nil,
        injectKey: (@MainActor (PostedKeyEvent) -> Bool)? = nil,
        injectScroll: (@MainActor (PostedScrollEvent) -> Bool)? = nil,
        logInjectionResult: (@MainActor (OSLogType, UInt64, String) -> Void)? = nil,
        logVideoDiagnostics: (@MainActor (String) -> Void)? = nil,
        logSessionEnd: (@MainActor (String) -> Void)? = nil,
        diagnosticDebugLog: RollingDebugLog? = nil,
        cursorSource: (any CursorSource)? = nil,
        clipboard: (any Clipboard)? = nil,
        fileTransfers: FileTransferConfiguration? = nil,
        revealDroppedFiles: @escaping @MainActor ([URL]) -> Void = { _ in },
        transferSleep: @escaping TransferSleep = { try await Task.sleep(for: $0) },
        sleepBeforeReleaseRetry: @escaping @MainActor (ReleaseRetryPhase, Duration) async -> Void = { _, delay in
            try? await Task.sleep(for: delay)
        },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        timeoutReportFile: URL? = nil,
        makePeer: @escaping MakeHostPeer, send: @escaping SendSignalingMessage
    ) {
        self.power = power
        self.screenLock = screenLock
        self.sleepBeforeFrameCheck = sleepBeforeFrameCheck
        self.sleepWhileDisplaySwitches = sleepWhileDisplaySwitches
        self.notifications = notifications
        self.access = access
        self.displayModes = displayModes
        // A host that crashed while a session had switched the display mode puts it back first.
        displayModes?.restoreAfterRelaunch()
        self.makeCapture = makeCapture
        self.permissionProbe = permissionProbe
        self.cursorSource = cursorSource
        transferPresentation = TransferPresentation(sleep: transferSleep)
        self.clipboard = clipboard
        self.fileTransfers = fileTransfers
        self.revealDroppedFiles = revealDroppedFiles
        self.transferSleep = transferSleep
        self.sleepBeforeReleaseRetry = sleepBeforeReleaseRetry
        self.now = now
        self.timeoutReportFile = timeoutReportFile
        if let timeoutReportFile, let data = try? Data(contentsOf: timeoutReportFile),
           let saved = try? JSONDecoder().decode(SavedTimeoutReport.self, from: data),
           saved.resume.endReason == .hostGoServiceTimeout {
            pendingTimeoutReport = saved
        }
        self.makePeer = makePeer
        self.send = send
        let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "input")
        self.logger = logger
        self.diagnosticDebugLog = diagnosticDebugLog
        self.logInjectionResult = logInjectionResult ?? { level, eventID, outcome in
            let message = "Injection result eventID=\(eventID) outcome=\(outcome)"
            if level == .debug {
                logInputDebug(message, logger: logger, rollingLog: diagnosticDebugLog)
            } else {
                logger.log(level: level, "\(message, privacy: .public)")
            }
        }
        let videoLogger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "video")
        self.logVideoDiagnostics = logVideoDiagnostics ?? { message in
            videoLogger.notice("\(message, privacy: .public)")
        }
        self.logSessionEnd = logSessionEnd ?? { message in
            logger.notice("\(message, privacy: .public)")
        }
        let quartz = QuartzInputInjector()
        postMouse = inject ?? quartz.post
        postKey = injectKey ?? quartz.post
        postScroll = injectScroll ?? quartz.post
        self.secondsSinceLocalInput = secondsSinceLocalInput
        permissions = HostPermissions(
            screenRecording: access.screenRecordingGranted ? .checking : .missing,
            accessibility: access.accessibilityGranted
        )
        power?.preventSystemSleep()
        fileTransfers?.scheduleStagingCleanup()
        if startsPermissionChecks { startPermissionChecks() }
        if let thumbnails {
            let reporter = HostThumbnailReporter(source: thumbnails, canCapture: { [weak self] in
                self?.mayCaptureThumbnail ?? false
            }, now: now, pendingStateReport: { [weak self] in self?.statusReports?.last })
            self.thumbnails = reporter
            showsThumbnails = reporter.enabled
            showsThumbnailsToShareCodeUsers = reporter.showsToShareCodeUsers
        }
        screenLock?.onChange = { [weak self] in
            if self?.screenLock?.isLocked == true { self?.thumbnails?.screenLocked() }
            self?.refreshCaptureInterruption(restart: true)
            self?.reportStatus()
        }
    }

    /// Checks the permissions now and every two seconds from then on. The host does not check them before it signs
    /// in (DKS-510): the screen recording check captures the display once.
    public func startPermissionChecks() {
        guard !permissionChecksStarted else { return }
        permissionChecksStarted = true
        schedulePermissionCheck()
        scheduleNotificationPermissionCheck()
        permissionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                self?.schedulePermissionCheck()
                self?.scheduleNotificationPermissionCheck()
                self?.refreshCaptureInterruption(restart: true)
                self?.reportStatus()
            }
        }
    }

    /// Stops the checks `startPermissionChecks` began, after the host signed out (DKS-524).
    public func stopPermissionChecks() {
        guard permissionChecksStarted else { return }
        permissionChecksStarted = false
        permissionMonitor?.cancel()
        permissionMonitor = nil
        invalidateScreenCheck()
    }

    deinit {
        permissionMonitor?.cancel()
        screenCheck?.cancel()
        notificationPermissionCheck?.cancel()
    }

    public func requestPermission(_ permission: PrivacySettings) {
        switch permission {
        case .screenRecording:
            requestedScreenRecording = true
        case .accessibility:
            guard !accessibilityResetInProgress else { return }
            if !permissions.accessibility { accessibilityRecovery = .initial }
        }
        access.requestAuthorization(permission)
        access.openSettings(permission.url)
        schedulePermissionCheck()
    }

    public func enableNotifications() async {
        guard let notifications else { return }
        let authorization = await notifications.authorizationStatus()
        switch authorization.action {
        case .authorize: await notifications.requestAuthorization()
        case .openSettings: notifications.openSettings()
        case nil: break
        }
        scheduleNotificationPermissionCheck()
    }

    private func scheduleNotificationPermissionCheck() {
        guard let notifications, notificationPermissionCheck == nil else { return }
        notificationPermissionCheck = Task { [weak self] in
            let authorization = await notifications.authorizationStatus()
            self?.notificationAuthorization = authorization
            self?.notificationPermissionCheck = nil
        }
    }

    public func resetAccessibility() async {
        guard !accessibilityResetInProgress, accessibilityActions.contains(.resetAccessibility) else { return }
        accessibilityRecovery = .resetting
        let result = await access.resetAccessibility()
        accessibilityRecovery = .finished(result)
        if result == .reset { access.requestAuthorization(.accessibility) }
        access.openSettings(PrivacySettings.accessibility.url)
        schedulePermissionCheck()
    }

    public convenience init(
        capture: any DisplayCapture, power: (any HostPowerManagement)? = nil,
        notifications: (any HostNotificationAccess)? = nil, access: any HostPermissionAccess,
        displayModes: SessionDisplayModes? = nil,
        screenLock: (any HostScreenLock)? = nil,
        secondsSinceLocalInput: (@MainActor () -> TimeInterval)? = nil,
        thumbnails: HostThumbnailing? = nil,
        sleepBeforeFrameCheck: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sleepWhileDisplaySwitches: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        inject: (@MainActor (PostedMouseEvent) -> Bool)? = nil,
        injectKey: (@MainActor (PostedKeyEvent) -> Bool)? = nil,
        injectScroll: (@MainActor (PostedScrollEvent) -> Bool)? = nil,
        logInjectionResult: (@MainActor (OSLogType, UInt64, String) -> Void)? = nil,
        logVideoDiagnostics: (@MainActor (String) -> Void)? = nil,
        logSessionEnd: (@MainActor (String) -> Void)? = nil,
        diagnosticDebugLog: RollingDebugLog? = nil,
        cursorSource: (any CursorSource)? = nil,
        clipboard: (any Clipboard)? = nil,
        fileTransfers: FileTransferConfiguration? = nil,
        revealDroppedFiles: @escaping @MainActor ([URL]) -> Void = { _ in },
        transferSleep: @escaping TransferSleep = { try await Task.sleep(for: $0) },
        makePeer: @escaping MakeHostPeer, send: @escaping SendSignalingMessage
    ) {
        self.init(makeCapture: { capture }, permissionProbe: capture, power: power,
                  notifications: notifications, access: access, displayModes: displayModes,
                  screenLock: screenLock, secondsSinceLocalInput: secondsSinceLocalInput, thumbnails: thumbnails,
                  sleepBeforeFrameCheck: sleepBeforeFrameCheck,
                  sleepWhileDisplaySwitches: sleepWhileDisplaySwitches,
                  inject: inject, injectKey: injectKey, injectScroll: injectScroll,
                  logInjectionResult: logInjectionResult, logVideoDiagnostics: logVideoDiagnostics,
                  logSessionEnd: logSessionEnd, diagnosticDebugLog: diagnosticDebugLog,
                  cursorSource: cursorSource, clipboard: clipboard, fileTransfers: fileTransfers,
                  revealDroppedFiles: revealDroppedFiles, transferSleep: transferSleep,
                  makePeer: makePeer, send: send)
    }

    public func cancelFileTransfer(_ id: UUID) {
        session?.clipboardTransfer?.cancelFileTransfer(id)
    }

    public func receive(_ message: SignalingMessage) async throws {
        try await handle(message)?.value
    }

    private func handle(_ message: SignalingMessage) -> Task<Void, Error>? {
        guard !isShuttingDown else { return nil }
        if message.kind == .sessionStarted { lastSessionActivityAt = now() }
        switch message.payload {
        case let .sessionStarted(id, _, _, _, _, _) where isUpdating:
            return Task { [send] in
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: .hostUpdating)))
            }
        case let .sessionStarted(id, iceServers, name, installationID, reconnecting, _)
            where session == nil && admission == nil:
            if reconnecting, let installationID, installationID == timedOutControllerID {
                return Task { [send] in
                    try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: .hostGoServiceTimeout)))
                }
            }
            if let installationID, let expiresAt = recentlyDisconnectedControllers[installationID], now() < expiresAt {
                return Task { [send] in
                    try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: .hostEndedSession)))
                }
            }
            pendingSessionEnd = nil
            timedOutControllerID = nil
            sessionAwaitingEndReasonID = nil
            selectedSessionPath = nil
            inputChannelReady = false
            state = .connecting
            let replacingInterruptedSession = reconnecting && installationID != nil
                && installationID == interruptedController?.installationID
            replacedSessionTiming = replacingInterruptedSession ? interruptedController?.timing : nil
            controllerName = name
            controllerInstallationID = installationID
            interruptedController = nil
            let task = Task {
                do {
                    try await startSession(id: id, iceServers: iceServers, reconnecting: reconnecting,
                                           replacingInterruptedSession: replacingInterruptedSession)
                } catch {
                    guard admission?.id == id, !Task.isCancelled else { throw error }
                    if session != nil {
                        await finish(.networkInterrupted, notify: true)?.value
                    } else {
                        try await reportEnd(id: id, reason: .networkInterrupted, after: nil)
                    }
                }
                if admission?.id == id, !Task.isCancelled { admission = nil }
            }
            admission = (id, task)
            return task
        case let .inputChannelProbe(id):
            let open = session?.id == id && inputChannelReady
            return Task { [send] in
                try await send(SignalingMessage(.inputChannelReady(sessionID: id, open: open)))
            }
        case let .sessionEnded(id, reason) where session?.id == id || admission?.id == id:
            if sessionTiming != nil {
                logInputChannelEnd(reason)
            }
            _ = finish(reason, notify: false)
        case let .sessionEnded(id, reason) where sessionAwaitingEndReasonID == id:
            sessionAwaitingEndReasonID = nil
            if pendingSessionEnd?.sessionID == id { pendingSessionEnd = nil }
            logInputChannelEnd(reason)
            sessionDisconnected(reason)
        case let .answer(id, sdp) where session?.id == id:
            let current = session
            current?.receiveDescription(sdp, type: .answer, send: send) { [weak self, weak current] in
                guard let self, let current, self.session === current else { return }
                await self.finish(.networkInterrupted, notify: true)?.value
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            session?.addRemoteCandidate(candidate)
        default:
            break
        }
        return nil
    }

    private func startSession(
        id: String, iceServers: [ICEServer], reconnecting: Bool, replacingInterruptedSession: Bool
    ) async throws {
        try Task.checkCancellation()
        schedulePermissionCheck()
        if let sessionCleanup {
            // The Go service sends the old end before the new start. Finish local cleanup
            // before creating a fresh peer, even when its capture adapter is different.
            await sessionCleanup.value
            try Task.checkCancellation()
            self.sessionCleanup = nil
            schedulePermissionCheck()
        }
        if shouldWaitForScreenCheck {
            guard await waitForScreenCheck(sessionID: id) else { return }
        }
        guard !Task.isCancelled else { return }
        if try await rejectIfMissingPermissions(sessionID: id) { return }

        let peer = try makePeer(iceServers, videoConfiguration.codec)
        let current = SignalingSession(id: id, peer: peer)
        session = current
        sessionDiagnosticsLines = ["本次会话暂无统计。"]
        power?.declareUserActivity()
        power?.preventDisplaySleep()
        let capture = makeCapture()
        var iceInterrupted = false
        peer.onICEConnectivityChange = { [weak self, weak current, weak capture] change in
            guard let self, let current, session === current else { return }
            let recovered = iceInterrupted && change == .restored
            iceInterrupted = change == .disconnected
            if recovered { capture?.refreshStaticFrame() }
        }
        current.observePath { [weak self, weak current] path in
            guard let self, let current, self.session === current else { return }
            switch path {
            case .direct: self.selectedSessionPath = .direct
            case .relay: self.selectedSessionPath = .relay
            case .connecting: self.selectedSessionPath = nil
            case .failed, .iceFailed, .networkPathChanged:
                self.logger.notice("Session interrupted reason=\(path.rawValue, privacy: .public)")
                let reason: DisconnectReason = switch path {
                case .networkPathChanged: .networkPathChanged
                // Before the input channel opens, ICE failing means no direct or relayed path worked (DKS-273).
                // A reconnect attempt leaves the verdict to the controller's 60-second budget.
                case .iceFailed where !self.inputChannelReady && !reconnecting: .iceFailed(iceServers: iceServers)
                default: .networkInterrupted
                }
                await self.finish(reason, notify: true, awaitRemoteEnd: reason == .networkInterrupted)?.value
                return
            }
            self.refreshSessionPath()
        }
        let sink = SessionVideoSink(try peer.addSharedDisplayTrack(configuration: videoConfiguration))
        captureSink = sink
        try peer.createDataChannel(label: SessionDataChannelLabel.input.rawValue)
        do {
            try peer.createDataChannel(label: SessionDataChannelLabel.pointer.rawValue)
        } catch {
            logger.notice("无法创建 pointer 通道，移动将使用 input。错误 \(String(describing: error), privacy: .public)")
        }
        current.installClipboardTransfer(clipboard: clipboard, role: .host, sleep: transferSleep, files: fileTransfers) {
            [weak self, weak current] event in
            guard let self, let current, session === current else { return }
            if case let .file(.receivedDrop(urls)) = event { revealDroppedFiles(urls) }
            transferPresentation.receive(event)
        }
        try peer.createDataChannel(label: SessionDataChannelLabel.transfer.rawValue)
        // Retry a restore macOS refused at the end of the last session, before the display is shared again.
        _ = displayModes?.restore()
        guard let sharedDisplay = capture.mainDisplay else { throw DisplayCaptureError.mainDisplayUnavailable }
        self.capture = capture
        self.sharedDisplay = sharedDisplay
        capture.onDisplayConfigurationChange = { [weak self, weak current] in
            guard let current else { return }
            _ = self?.checkSharedDisplay(for: current)
        }
        capture.onCaptureStopped = { [weak self, weak current] error in
            guard let self, let current, session === current else { return }
            // While the host itself stops, restarts or starts capture, the stream being replaced may report its
            // stop; the operation reports its own failure.
            guard captureOperation == nil, captureStartup == nil else {
                logger.notice("Ignored a stop of the stream being replaced: \(String(describing: error), privacy: .public)")
                return
            }
            logger.error("System stopped capture: \(String(describing: error), privacy: .public)")
            captureFailed(error)
        }
        startCursorSync(for: current, peer: peer)
        if replacingInterruptedSession, case let .background(mode, task) = inputReleaseRetry {
            task.cancel()
            inputReleaseRetry = .awaitingReplacementRelease(mode: mode)
        }
        startInput(for: current)
        videoSampling = HostVideoSampling(at: .now, counts: capture.frameCounts)
        let deliveredBeforeStart = capture.frameCounts.delivered
        guard try await startCapture(capture, sharing: sharedDisplay, for: current, sendingTo: sink) else { return }
        startVideoSampling(for: current, peer: peer, capture: capture)

        let offer: Result<String, any Error>
        do { offer = .success(try await peer.makeOffer()) }
        catch { offer = .failure(error) }
        guard try await canContinueStarting(current) else { return }
        let sdp = try offer.get()
        if permissions.screenRecording == .checking {
            guard try await startCapture(
                capture, sharing: sharedDisplay, for: current, sendingTo: sink, replacingCapture: true
            ) else { return }
        }
        captureEstablished = true
        checkFirstFrame(after: deliveredBeforeStart, restartedOnce: false)
        refreshCaptureInterruption(restart: true)
        try await current.announce(sdp, type: .offer, send: send)
    }

    private func startVideoSampling(
        for current: SignalingSession, peer: any HostSessionPeer, capture: any DisplayCapture
    ) {
        videoSamplingTask = Task { [weak self, weak current] in
            let clock = ContinuousClock()
            var deadline = clock.now + videoDiagnosticsInterval
            while !Task.isCancelled {
                do { try await clock.sleep(until: deadline) }
                catch { return }
                guard !Task.isCancelled, let current, self?.session === current else { return }
                let report = await peer.readStatistics()
                guard !Task.isCancelled, let self, self.session === current else { return }
                sessionRoundTripMilliseconds = report.selectedCandidatePair?.roundTripTimeSeconds.flatMap {
                    $0.isFinite && $0 >= 0 ? $0 * 1_000 : nil
                }
                guard var sample = videoSampling?.sample(
                    report, encoderAcceleration: peer.encoderAcceleration, counts: capture.frameCounts, at: clock.now
                ) else { return }
                sample.inputTiming = inputTiming.take()
                sample.displayMatch = displayMatch
                recordVideoDiagnostics(
                    "主机画面采样", sample: sample, largestKeyFrameBytes: report.outboundVideo?.largestKeyFrameBytes
                )
                if inputOpen {
                    pendingVideoDiagnostics = sample
                    flushPendingVideoDiagnostics(on: current.peer)
                    if pendingVideoDiagnostics != nil { retryInputSends(on: current) }
                }
                deadline = max(deadline + videoDiagnosticsInterval, clock.now + .seconds(1))
            }
        }
    }

    private func recordVideoDiagnostics(_ title: String, sample: HostVideoDiagnostics, largestKeyFrameBytes: Int?) {
        var lines = [title] + sample.diagnosticLines
        if let bytes = largestKeyFrameBytes {
            lines.append("最大关键帧：\(bytes) B")
        }
        sessionDiagnosticsLines = lines
        logVideoDiagnostics(lines.joined(separator: " | "))
    }

    private func startCursorSync(for current: SignalingSession, peer: any HostSessionPeer) {
        var sentHashes = Set<String>()
        var lastSent: CursorShape?
        cursorSource?.start { [weak self, weak current, weak peer] sample in
            guard let current, self?.session === current else { return }
            let reference = CursorShape(hash: sample.hash, hotSpotX: sample.hotSpotX, hotSpotY: sample.hotSpotY)
            guard reference != lastSent else { return }
            let shape = sentHashes.contains(sample.hash) ? reference : sample
            if await peer?.sendCursor(shape) == true {
                sentHashes.insert(sample.hash)
                lastSent = reference
            }
        }
    }

    private func startCapture(
        _ capture: any DisplayCapture, sharing sharedDisplay: SharedDisplayConfiguration, for session: SignalingSession,
        sendingTo sink: any SharedDisplayVideoSink, replacingCapture: Bool = false
    ) async throws -> Bool {
        var hasCapture = replacingCapture
        while true {
            if permissions.screenRecording == .checking {
                invalidateScreenCheck()
                captureCheckGeneration = screenCheckGeneration
            }
            let generation = screenCheckGeneration
            defer {
                if captureCheckGeneration == generation { captureCheckGeneration = nil }
            }
            let startup = Task { [capture, hasCapture, videoConfiguration] in
                try Task.checkCancellation()
                if hasCapture {
                    await capture.stop()
                    try Task.checkCancellation()
                }
                try await capture.start(displayID: sharedDisplay.id, configuration: videoConfiguration, sendingTo: sink)
            }
            captureStartup = startup
            let result = await startup.result
            // A display can disappear before AppKit delivers its change notification.
            guard !Task.isCancelled, checkSharedDisplay(for: session) else { return false }
            captureStartup = nil
            switch result {
            case .success:
                if permissions.screenRecording == .checking {
                    recordCaptureResult(.available, generation: generation)
                }
                guard try await canContinueStarting(session) else { return false }
                if permissions.screenRecording != .checking { return true }
                // A successful start under an older grant cannot verify the current one.
                hasCapture = true
            case .failure(let error as DisplayCaptureError) where error == .screenRecordingDenied:
                recordCaptureResult(.needsRestart, generation: generation)
                guard try await canContinueStarting(session) else { return false }
                hasCapture = false
            case .failure(let error):
                guard try await canContinueStarting(session) else { return false }
                throw error
            }
        }
    }

    private func checkSharedDisplay(for current: SignalingSession) -> Bool {
        guard session === current else { return false }
        let mainDisplay = capture?.mainDisplay
        // After startup, a display that goes offline pauses capture until it comes back.
        if let sharedDisplay, mainDisplay == sharedDisplay || (mainDisplay == nil && captureEstablished) {
            refreshCaptureInterruption(restart: true)
            return true
        }
        if captureEstablished, let mainDisplay {
            followSharedDisplay(mainDisplay, for: current)
            return true
        }
        _ = finish(.sharedDisplayChanged, notify: true)
        return false
    }

    /// Shares `display` from now on and restarts capture at its size, or lets a paused capture resume with it.
    private func followSharedDisplay(_ display: SharedDisplayConfiguration, for current: SignalingSession) {
        // The display can report the session's own mode a little differently from the mode list; that is no change
        // made on the Mac mini.
        let sessionMode = displayModes?.runsSessionMode(on: display.id) == true
        let change: HostDisplayChange = display.id == sharedDisplay?.id ? .resolution : .display
        logger.notice("Shared display now display=\(display.id, privacy: .public) \(Int(display.logicalSize.width), privacy: .public)×\(Int(display.logicalSize.height), privacy: .public) pt change=\(sessionMode ? "sessionMode" : change.rawValue, privacy: .public)")
        sharedDisplay = display
        // A mode the session chose was replaced. Restoring checks the mode again and leaves the owner's choice.
        if !sessionMode, displayMatch?.result == .switched { displayMatch = HostDisplayMatch(.changedOnHost) }
        beginDisplaySwitch(sessionMode ? nil : change)
        guard captureStopped == nil, let capture, let sink = captureSink else {
            refreshCaptureInterruption(restart: true)
            return
        }
        restartCapture(capture, sharing: display, for: current, sendingTo: sink, wakingDisplay: false)
    }

    private static func captureInterruption(for error: any Error) -> HostCaptureInterruption {
        switch error as? DisplayCaptureError {
        case .screenRecordingDenied: .screenRecordingNeedsRestart
        case .mainDisplayUnavailable: .displayDisconnected
        case nil: .captureFailed
        }
    }

    /// What currently keeps the shared display from being captured, apart from the capture stream itself.
    private func captureBlocker(_ capture: any DisplayCapture) -> HostCaptureInterruption? {
        switch permissions.screenRecording {
        case .missing: return .screenRecordingRevoked
        case .needsRestart: return .screenRecordingNeedsRestart
        case .checking, .available: break
        }
        if screenLock?.isLocked == true { return .screenLocked }
        return capture.mainDisplay == nil ? .displayDisconnected : nil
    }

    /// Pauses capture while something blocks it and restarts it once nothing does, without ending the session.
    private func refreshCaptureInterruption(restart: Bool) {
        guard let current = session, captureEstablished, let sharedDisplay, let capture, let sink = captureSink
        else { return }
        if capture.mainDisplay.map({ $0 != sharedDisplay }) == true {
            _ = checkSharedDisplay(for: current)
            return
        }
        let blocker = captureBlocker(capture)
        if let blocker {
            if captureStopped == nil { stopCapture(capture, for: current) }
            captureStopped = blocker
        } else if restart, captureStopped != nil, captureOperation == nil, permissions.screenRecording == .available,
                  captureRetry.map({ now() >= $0.at }) ?? true {
            restartCapture(capture, sharing: sharedDisplay, for: current, sendingTo: sink, wakingDisplay: false)
        }
        if captureNoFrames, capture.frameCounts.delivered > deliveredFramesAtStart { captureNoFrames = false }
        publishCaptureInterruption(blocker ?? captureStopped ?? (captureNoFrames ? .noFrames : nil))
    }

    private func stopCapture(_ capture: any DisplayCapture, for current: SignalingSession) {
        firstFrameCheck?.cancel()
        firstFrameCheck = nil
        let previous = captureOperation?.task
        runCaptureOperation { [weak self] isCurrent in
            await previous?.value
            await capture.stop()
            guard let self, session === current, !Task.isCancelled, isCurrent() else { return }
            captureOperation = nil
            refreshCaptureInterruption(restart: true)
        }
    }

    /// Runs one capture stop or restart. A later operation supersedes it, and `isCurrent` then reports false.
    private func runCaptureOperation(_ body: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void) {
        lastCaptureOperationID &+= 1
        let id = lastCaptureOperationID
        let isCurrent: @MainActor () -> Bool = { [weak self] in self?.captureOperation?.id == id }
        captureOperation = (id, Task { await body(isCurrent) })
    }

    private func restartCapture(
        _ capture: any DisplayCapture, sharing sharedDisplay: SharedDisplayConfiguration, for current: SignalingSession,
        sendingTo sink: any SharedDisplayVideoSink, wakingDisplay: Bool, afterModeSwitch: Bool = false
    ) {
        firstFrameCheck?.cancel()
        firstFrameCheck = nil
        if wakingDisplay { power?.declareUserActivity() }
        let deliveredBeforeStart = capture.frameCounts.delivered
        let previous = captureOperation?.task
        runCaptureOperation { [weak self, videoConfiguration] isCurrent in
            // Mode switches can follow each other faster than the adapter restarts.
            await previous?.value
            await capture.stop()
            let result: Result<Void, any Error>
            do {
                try Task.checkCancellation()
                try await capture.start(displayID: sharedDisplay.id, configuration: videoConfiguration, sendingTo: sink)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            // A stop queued behind this restart decides what happens next.
            guard let self, session === current, !Task.isCancelled, isCurrent() else { return }
            captureOperation = nil
            switch result {
            case .success:
                // The display changed again while this restart ran; one more restart catches up with every change.
                if let latest = self.sharedDisplay, latest != sharedDisplay {
                    logger.notice("Capture restarted at an outdated display configuration; restarting at the latest")
                    restartCapture(capture, sharing: latest, for: current, sendingTo: sink,
                                   wakingDisplay: false, afterModeSwitch: afterModeSwitch)
                    return
                }
                logger.notice("Capture restarted")
                captureStopped = nil
                captureRetry = nil
                if isSwitchingDisplay { settleDisplaySwitch(for: current) }
                checkFirstFrame(after: deliveredBeforeStart, restartedOnce: wakingDisplay)
                refreshCaptureInterruption(restart: false)
            case .failure(let error) where capture.mainDisplay != sharedDisplay:
                // The display changed again before AppKit reported it: follow it, or pause while it is gone.
                logger.notice("Capture restart failed while the display changed: \(String(describing: error), privacy: .public)")
                _ = checkSharedDisplay(for: current)
            case .failure(let error) where afterModeSwitch:
                logger.error("Capture restart after a display mode switch failed: \(String(describing: error), privacy: .public)")
                _ = finish(.networkInterrupted, notify: true)
            case .failure(let error):
                logger.error("Capture restart failed: \(String(describing: error), privacy: .public)")
                captureStopped = nil
                captureFailed(error)
            }
        }
    }

    /// Starts refusing mouse presses until capture runs at the new configuration, and releases held input
    /// like the end of a session does, so nothing stays pressed across the switch.
    private func beginDisplaySwitch(_ change: HostDisplayChange?) {
        let shown = displaySwitch?.change
        displaySwitch?.settle?.cancel()
        displaySwitch = DisplaySwitch(change: shown)
        abandonPendingMouseReleases()
        if !releaseAll() { updateReleaseRetry(.allInput) }
        guard let change, change != shown else { return }
        displaySwitch?.change = change
        sendCaptureStatus()
    }

    /// Lets mouse presses through again once the restarted capture's picture can have reached the controller.
    private func settleDisplaySwitch(for current: SignalingSession) {
        displaySwitch?.settle?.cancel()
        displaySwitch?.settle = Task { [weak self, sleepWhileDisplaySwitches] in
            do { try await sleepWhileDisplaySwitches(Self.displaySwitchSettleTime) } catch { return }
            guard let self, session === current, !Task.isCancelled else { return }
            let shown = displaySwitch?.change
            displaySwitch = nil
            if shown != nil { sendCaptureStatus() }
        }
    }

    /// Records why the stream stopped. A stream that stops while capture is already paused needs no retry of its
    /// own, so the restart after the pause does not wait for a backoff.
    private func captureFailed(_ error: any Error) {
        let declined = (error as? DisplayCaptureError) == .screenRecordingDenied
        if captureStopped == nil {
            captureStopped = Self.captureInterruption(for: error)
            if !declined { scheduleCaptureRetry() }
        }
        if declined { recordScreenRecordingDenied() }
        refreshCaptureInterruption(restart: false)
    }

    private func scheduleCaptureRetry() {
        let delay = captureRetry.map { min($0.delay * 2, Self.longestCaptureRetryDelay) } ?? Self.firstCaptureRetryDelay
        captureRetry = (now() + delay, delay)
    }

    /// A display that slept for hours can start capture without delivering frames.
    private func checkFirstFrame(after deliveredBeforeStart: UInt64, restartedOnce: Bool) {
        guard let current = session, let capture else { return }
        deliveredFramesAtStart = deliveredBeforeStart
        firstFrameCheck?.cancel()
        firstFrameCheck = Task { [weak self, sleepBeforeFrameCheck] in
            do { try await sleepBeforeFrameCheck(Self.firstFrameTimeout) } catch { return }
            guard let self, session === current, !Task.isCancelled else { return }
            firstFrameCheck = nil
            guard captureStopped == nil, captureOperation == nil,
                  capture.frameCounts.delivered == deliveredBeforeStart,
                  captureEstablished, let sharedDisplay, let sink = captureSink else { return }
            if restartedOnce {
                logger.error("No captured frame after waking the display and restarting capture")
                captureNoFrames = true
                refreshCaptureInterruption(restart: false)
            } else {
                logger.notice("No captured frame yet; waking the display and restarting capture")
                restartCapture(capture, sharing: sharedDisplay, for: current, sendingTo: sink, wakingDisplay: true)
            }
        }
    }

    private func publishCaptureInterruption(_ interruption: HostCaptureInterruption?) {
        guard interruption != captureInterruption else { return }
        captureInterruption = interruption
        logger.notice("Capture interruption=\(interruption?.rawValue ?? "none", privacy: .public)")
        sendCaptureStatus()
    }

    private func sendCaptureStatus() {
        guard inputOpen, inputChannelReady, let session else { return }
        pendingCaptureStatus = HostCaptureStatus(interruption: captureInterruption, displayChange: displaySwitch?.change)
        flushPendingCaptureStatus(on: session.peer)
        if pendingCaptureStatus != nil { retryInputSends(on: session) }
    }

    private func flushPendingCaptureStatus(on peer: any SessionPeer) {
        guard let status = pendingCaptureStatus, let peer = peer as? any HostSessionPeer,
              peer.sendCaptureStatus(status) else { return }
        pendingCaptureStatus = nil
    }

    /// Switches the shared display to a mode shaped like `requested`, or back to its own mode for `nil`.
    private func matchDisplay(_ requested: ControllerScreen?, for current: SignalingSession) {
        guard let displayModes, let display = sharedDisplay else { return }
        let screen = requested?.isValid == true ? requested : nil
        guard screen != matchedScreen else { return }
        matchedScreen = screen
        let changed: DisplayMode?
        if let screen {
            (displayMatch, changed) = displayModes.match(screen, on: display.id)
        } else {
            displayMatch = nil
            changed = displayModes.restore().flatMap { $0.display == display.id ? $0.mode : nil }
        }
        guard let changed else { return }
        // The switch comes from this session, so the display change it causes is expected.
        sharedDisplay = changed.sharedDisplay(display.id)
        beginDisplaySwitch(nil)
        restartCaptureAfterModeSwitch(for: current)
    }

    /// Restarts capture at the shared display's new size. The video track and its encoder follow the new frames.
    /// While capture is paused, the restart after the pause uses the new size instead.
    private func restartCaptureAfterModeSwitch(for current: SignalingSession) {
        guard captureEstablished, captureStopped == nil, let capture, let sink = captureSink, let display = sharedDisplay
        else { return }
        restartCapture(capture, sharing: display, for: current, sendingTo: sink, wakingDisplay: false, afterModeSwitch: true)
    }

    private func canContinueStarting(_ session: SignalingSession) async throws -> Bool {
        guard self.session === session, !Task.isCancelled else { return false }
        schedulePermissionCheck()
        if shouldWaitForScreenCheck {
            guard await waitForScreenCheck(sessionID: session.id) else { return false }
        }
        guard self.session === session, !Task.isCancelled else { return false }
        return try await !rejectIfMissingPermissions(sessionID: session.id)
    }

    private func rejectIfMissingPermissions(sessionID: String) async throws -> Bool {
        guard let reason = permissions.unavailablePermissionReason() else { return false }
        try await reportEnd(id: sessionID, reason: reason, after: stopSession())
        return true
    }

    private func reportEnd(id: String, reason: DisconnectReason, after cleanup: Task<Void, Never>?) async throws {
        sessionDisconnected(reason)
        await cleanup?.value
        guard !Task.isCancelled else { return }
        // The service can accept the next session before this write returns.
        admission = nil
        try await send(SignalingMessage(.sessionEnded(
            sessionID: id, reason: reason.reportedToGoService
        )))
    }

    public func runSignaling(on connection: any SignalingConnection, name: String, installationID: String) async throws {
        try await runSignaling(on: connection, registration: HostSignaling.registration(name: name, installationID: installationID))
    }

    /// `receiveShareCode` gets the share code messages (DKS-488), which `HostSignaling` handles.
    func runSignaling(
        on connection: any SignalingConnection, registration: SignalingMessage,
        didRegister: @escaping @MainActor () -> Void = {},
        shouldReceive: @escaping @MainActor () -> Bool = { true },
        receiveShareCode: @escaping @MainActor (SignalingMessage) -> Void = { _ in }
    ) async throws {
        var sendError: (any Error)?
        var reader: Task<Void, Error>?
        let task = Task {
            try await connection.run(registering: {
                let resume: SessionResume?
                if self.inputChannelReady, let session = self.session, let peerID = self.controllerInstallationID {
                    let elapsed = self.sessionTiming?.startedAt.duration(to: self.now()).components.seconds ?? 0
                    resume = SessionResume(sessionID: session.id, peerInstallationID: peerID, elapsedSeconds: elapsed)
                } else if let timeout = self.pendingTimeoutReport, timeout.credentialFingerprint == self.registrationFingerprint {
                    resume = timeout.resume
                    self.timedOutControllerID = timeout.resume.peerInstallationID
                } else {
                    resume = self.pendingSessionEnd ?? registration.sessionResume
                }
                try await connection.send(SignalingMessage(registration.payload, authorization: registration.authorization,
                                                            sessionResume: resume,
                                                            deviceCredential: registration.deviceCredential))
                self.startReportingStatus(on: connection)
                self.thumbnails?.start(on: connection)
                didRegister()
            }, receiving: { message in
                guard !Task.isCancelled, shouldReceive() else { return }
                if case .sessionEnded(let id, .hostGoServiceTimeout) = message.payload {
                    if self.hasPendingGoServiceTimeout(sessionID: id) { self.storeTimeoutReport(nil) }
                    return
                }
                switch message.kind {
                case .shareCode, .shareCodeState:
                    receiveShareCode(message)
                    return
                default:
                    break
                }
                guard let admission = self.handle(message) else { return }
                Task {
                    do { try await admission.value }
                    catch {
                        guard !admission.isCancelled else { return }
                        sendError = error
                        reader?.cancel()
                    }
                }
            })
        }
        registrationFingerprint = registration.deviceCredential.map { Data(SHA256.hash(data: Data($0.utf8))) }
        reader = task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        reader = nil
        stopReportingStatus()
        thumbnails?.stop()
        let outcome = sendError.map { Result<Void, any Error>.failure($0) } ?? result
        if case .failure(let error) = outcome, let exit = error as? SignalingExit {
            let wasAwaitingEndReason = sessionAwaitingEndReasonID != nil
            sessionAwaitingEndReasonID = nil
            if exit == .deviceRemoved || exit == .credentialRejected || exit == .accountRequired {
                pendingSessionEnd = nil
                if wasAwaitingEndReason { sessionDisconnected(.hostDisconnected) }
                _ = finish(.hostDisconnected, notify: false)
            } else {
                _ = finish(.networkInterrupted, notify: false)
            }
            throw exit
        }
        if Task.isCancelled { sessionAwaitingEndReasonID = nil }
        if !inputChannelReady || Task.isCancelled {
            _ = finish(.networkInterrupted, notify: false, awaitRemoteEnd: !Task.isCancelled)
        }
        try outcome.get()
    }

    func goServiceConnectionLost() {
        guard session != nil, goServiceOutage == nil else { return }
        let deadline = now() + .seconds(600)
        let warningAt = deadline - .seconds(300)
        let timer = Task { [weak self, sleepUntilGoServiceOutageDeadline] in
            do {
                try await sleepUntilGoServiceOutageDeadline(warningAt)
                guard !Task.isCancelled else { return }
                self?.refreshGoServiceWarning()
                try await sleepUntilGoServiceOutageDeadline(deadline)
            } catch { return }
            guard !Task.isCancelled else { return }
            _ = self?.endOnPurpose(.hostGoServiceTimeout)
        }
        goServiceOutage = (warningAt, deadline, timer)
    }

    func goServiceConnectionConfirmed() {
        guard let outage = goServiceOutage else { return }
        if now() >= outage.deadline {
            _ = endOnPurpose(.hostGoServiceTimeout)
        } else {
            outage.timer.cancel()
            goServiceOutage = nil
            refreshGoServiceWarning()
        }
    }

    private func refreshGoServiceWarning() {
        guard let session, !flushGoServiceWarning(on: session.peer) else { return }
        retryInputSends(on: session)
    }

    private func flushGoServiceWarning(on peer: any SessionPeer) -> Bool {
        guard inputOpen, inputChannelReady, let peer = peer as? any HostSessionPeer else { return true }
        var active = false
        if let outage = goServiceOutage {
            let time = now()
            guard time < outage.deadline else { return true }
            active = time >= outage.warningAt
        }
        // Retry only the current state. A warning held back by the channel can expire before it is sent.
        guard active != sentGoServiceWarning else { return true }
        guard peer.sendGoServiceWarning(active) else { return false }
        sentGoServiceWarning = active
        return true
    }

    func hasPendingGoServiceTimeout(sessionID: String) -> Bool {
        guard let pendingTimeoutReport else { return false }
        return pendingTimeoutReport.resume.sessionID == sessionID
            && pendingTimeoutReport.credentialFingerprint == registrationFingerprint
    }

    private func storeTimeoutReport(_ report: SavedTimeoutReport?) {
        pendingTimeoutReport = report
        guard let file = timeoutReportFile else { return }
        do {
            if let report {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(report).write(to: file, options: .atomic)
            } else if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            logger.error("Could not save the pending Go service timeout report: \(String(describing: error), privacy: .public)")
        }
    }

    public func disconnect() async {
        await disconnectManually(installationID: menuDisconnectControllerInstallationID)?.value
    }

    public func disconnectFromMenu(installationID: String?) {
        _ = disconnectManually(installationID: installationID)
    }

    public func disconnectController(installationID: String) async {
        await disconnectManually(installationID: installationID)?.value
    }

    private func disconnectManually(installationID: String?) -> Task<Void, Never>? {
        if let installationID {
            let time = now()
            recentlyDisconnectedControllers = recentlyDisconnectedControllers.filter { time < $0.value }
            recentlyDisconnectedControllers[installationID] = time + .seconds(10)
            if interruptedController?.installationID == installationID { interruptedController = nil }
        }
        guard state.active, controllerInstallationID == installationID else { return nil }
        return endOnPurpose(.peerEnded)
    }

    /// Ends a session the host ends itself. The controller hears it over the input channel even while the
    /// Go service is unreachable, and stops instead of reconnecting (DKS-483).
    private func endOnPurpose(_ reason: DisconnectReason) -> Task<Void, Never>? {
        var sent = false
        if inputChannelReady, let peer = session?.peer as? any HostSessionPeer {
            sent = peer.sendSessionEnd(reason: reason)
            logger.notice("Sent session end over the input channel reason=\(reason.rawValue, privacy: .public) accepted=\(sent, privacy: .public)")
        }
        return finish(reason, notify: true, allowTimeForSessionEnd: sent && reason == .hostGoServiceTimeout)
    }

    public func menuStatus(goService: HostGoServiceConnectionState, now: ContinuousClock.Instant = .now) -> HostMenuStatus {
        let elapsed = sessionTiming?.elapsed(at: now) ?? .zero
        return HostMenuStatus(
            goService: goService.menuRow,
            permissions: permissionChecksStarted
                ? permissions.menuRow(notification: notificationPermissionStatus)
                : HostMenuStatus.Row("登录后检测", action: .openSignIn),
            session: state.menuRow(controller: controllerName, elapsed: elapsed,
                                   roundTripMilliseconds: sessionRoundTripMilliseconds,
                                   captureInterruption: captureInterruption, installationID: controllerInstallationID),
            // After someone picked another mode on the Mac mini, the session's mode is no longer in effect.
            displayAdjustment: displayModes?.isAdjusted == true && displayMatch?.result != .changedOnHost
                ? HostMenuStatus.displayAdjustedNotice : nil,
            showsPermissionDetails: permissionChecksStarted
                && permissions.needUser(notification: notificationPermissionStatus)
        )
    }

    public func close() async {
        sessionAwaitingEndReasonID = nil
        _ = finish(.networkInterrupted, notify: false)
        await cleanupTask?.value
    }

    /// Ends the current session for an update the owner chose to install now (DKS-504), with `hostUpdating` on the
    /// input channel and to the Go service (DKS-595).
    func endForUpdate() -> Task<Void, Never>? {
        endOnPurpose(.hostUpdating)
    }

    /// Ends the current session before the host signs out. Unlike shutdown, the engine keeps running.
    func endForSignOut() -> Task<Void, Never>? {
        endOnPurpose(.hostDisconnected)
    }

    func endForShutdown() -> Task<Void, Never>? {
        guard !isShuttingDown else { return cleanupTask }
        isShuttingDown = true
        _ = endOnPurpose(.hostDisconnected)
        power?.allowSystemSleep()
        if let delivery = notificationDelivery {
            let previousCleanup = cleanupTask
            cleanupTask = Task {
                await previousCleanup?.value
                await delivery.value
            }
        }
        return cleanupTask
    }

    private func finish(
        _ reason: DisconnectReason, notify: Bool, awaitRemoteEnd: Bool = false, allowTimeForSessionEnd: Bool = false
    ) -> Task<Void, Never>? {
        guard let id = session?.id ?? admission?.id else { return nil }
        // The Go service may deliver the remote end after local media and input cleanup.
        if awaitRemoteEnd, sessionTiming != nil { sessionAwaitingEndReasonID = id }
        admission?.task.cancel()
        admission = nil
        permissionWait?.updates.finish()
        permissionWait = nil
        var timeoutReport: SavedTimeoutReport?
        if notify, let controllerInstallationID {
            let report = SessionResume(sessionID: id, peerInstallationID: controllerInstallationID,
                                       endReason: reason.reportedToGoService)
            if reason == .hostGoServiceTimeout {
                timeoutReport = SavedTimeoutReport(resume: report, credentialFingerprint: registrationFingerprint)
                timedOutControllerID = controllerInstallationID
            } else {
                pendingSessionEnd = report
            }
        }
        sessionDisconnected(reason)
        let previousCleanup = cleanupTask
        let captureStop = stopSession(allowTimeForSessionEnd: allowTimeForSessionEnd)
        if let timeoutReport { storeTimeoutReport(timeoutReport) }
        if notify {
            let reported = reason.reportedToGoService
            let task = Task { [send] in
                let notification = Task {
                    try? await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reported)))
                }
                await captureStop?.value
                await previousCleanup?.value
                await notification.value
            }
            cleanupTask = task
            return task
        }
        return captureStop
    }

    private func refreshSessionPath(at now: ContinuousClock.Instant? = nil) {
        if case .inputChannelClosed = state { return }
        let nextState: HostSessionState = switch inputChannelReady ? selectedSessionPath : nil {
        case .direct: .direct
        case .relay: .relay
        case nil: .connecting
        }
        sessionTiming?.update(isConnected: nextState != .connecting, at: now ?? self.now())
        state = nextState
    }

    private func inputChannelOpened() {
        guard inputOpen, sessionTiming == nil else { return }
        inputChannelReady = true
        let now = self.now()
        sessionTiming = replacedSessionTiming ?? SessionTiming(startedAt: now)
        replacedSessionTiming = nil
        refreshSessionPath(at: now)
        if captureInterruption != nil || displaySwitch?.change != nil { sendCaptureStatus() }
        refreshGoServiceWarning()
        postSessionNotification(sentenceNamingTheController(then: "正在查看并控制这台 Mac"))
    }

    private func sessionDisconnected(_ reason: DisconnectReason) {
        if sessionTiming != nil {
            // The same reason and wording as the menu and the controller (DKS-273), as a whole sentence (DKS-541).
            postSessionNotification(sentenceNamingTheController(after: "与", then: reason.endedNormally
                ? "的会话已结束"
                : "的会话\(SessionState.disconnected(reason).label)"))
        }
        // A reconnect attempt that never opened its input channel still carries the interrupted session's time.
        var endedTiming = sessionTiming ?? replacedSessionTiming
        endedTiming?.update(isConnected: false, at: now())
        sessionTiming = nil
        replacedSessionTiming = nil
        if case let .disconnected(previous) = state, previous != reason {
            // The peer's explicit reason replaced a provisional one: still one disconnect.
            sessionLogger.notice("Session end reason corrected from=\(previous.rawValue, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
        } else if state != .disconnected(reason) {
            sessionLogger.notice("Session ended reason=\(reason.rawValue, privacy: .public)")
        }
        state = .disconnected(reason)
        controllerName = nil
        if reason.isInterruption || reason == .controllerDisconnected {
            if let controllerInstallationID {
                interruptedController = (controllerInstallationID, now() + Self.interruptedSessionMenuDuration,
                                         endedTiming)
            }
        } else {
            interruptedController = nil
        }
        controllerInstallationID = nil
    }

    private func logInputChannelEnd(_ reason: DisconnectReason) {
        let classification = switch reason {
        case _ where reason.endedNormally: "normal"
        case _ where reason.isInterruption: "interrupted"
        default: "unconfirmed"
        }
        logSessionEnd("Input channel end classification=\(classification) reason=\(reason.rawValue)")
    }

    /// A session notification that names the session's controller between `start` and `rest`: 「控制端 工作电脑」
    /// keeps the name apart with spaces, 「未知控制端」 needs none (DKS-577).
    private func sentenceNamingTheController(after start: String = "", then rest: String) -> String {
        start + (controllerName.map { "控制端 \($0) \(rest)" } ?? unknownControllerName + rest)
    }

    private func postSessionNotification(_ body: String) {
        guard let notifications else { return }
        let (eventAuthorization, result) = AsyncStream.makeStream(of: HostNotificationAuthorization.self)
        notifications.readAuthorization { status in
            result.yield(status)
            result.finish()
        }
        notificationDelivery = Task { [previous = notificationDelivery] in
            await previous?.value
            var eventStatus = eventAuthorization.makeAsyncIterator()
            guard await eventStatus.next() == .authorized,
                  await notifications.authorizationStatus() == .authorized
            else { return }
            await notifications.post(body: body)
        }
    }

    private func stopSession(allowTimeForSessionEnd: Bool = false) -> Task<Void, Never>? {
        guard let current = session else { return nil }
        goServiceOutage?.timer.cancel()
        goServiceOutage = nil
        captureSink?.stopAcceptingFrames()
        captureSink = nil
        cursorSource?.stop()
        if inputOpen { logger.notice("Closing input channel during session teardown") }
        stopReceivingInput(on: current)
        let previousInput = inputTask
        let capture = self.capture
        videoSamplingTask?.cancel()
        videoSamplingTask = nil
        sessionRoundTripMilliseconds = nil
        let sampling = videoSampling
        videoSampling = nil
        capture?.onDisplayConfigurationChange = nil
        capture?.onCaptureStopped = nil
        _ = displayModes?.restore()
        sharedDisplay = nil
        matchedScreen = nil
        displayMatch = nil
        let startup = captureStartup
        startup?.cancel()
        captureStartup = nil
        captureCheckGeneration = nil
        let operation = captureOperation?.task
        operation?.cancel()
        captureOperation = nil
        firstFrameCheck?.cancel()
        firstFrameCheck = nil
        captureEstablished = false
        captureStopped = nil
        captureNoFrames = false
        captureRetry = nil
        captureInterruption = nil
        displaySwitch?.settle?.cancel()
        displaySwitch = nil
        transferPresentation.reset()
        session = nil
        self.capture = nil
        power?.allowDisplaySleep()
        let finalStatistics: Task<Void, Never>?
        if let capture, let sampling, let peer = current.peer as? any HostSessionPeer {
            let counts = capture.frameCounts
            let endedAt = ContinuousClock.now
            let finalReport = current.close(readFinalHostStatistics: true, allowTimeForSessionEnd: allowTimeForSessionEnd)
            finalStatistics = Task { [weak self] in
                let report = await finalReport?.value
                let summary = sampling.summary(
                    finalReport: report, encoderAcceleration: peer.encoderAcceleration, counts: counts, at: endedAt
                )
                let title = report?.outboundVideo == nil ? "主机画面会话汇总（RTP 为最近可用采样）" : "主机画面会话汇总"
                self?.recordVideoDiagnostics(
                    title, sample: summary,
                    largestKeyFrameBytes: report?.outboundVideo?.largestKeyFrameBytes ?? sampling.largestKeyFrameBytes
                )
            }
        } else {
            finalStatistics = current.close(allowTimeForSessionEnd: allowTimeForSessionEnd).map { closing in
                Task { _ = await closing.value }
            }
        }

        guard let capture else { return finalStatistics }
        let finished = Task {
            await previousInput?.value
            // The adapter can complete startup after cancellation.
            _ = await startup?.result
            await operation?.value
            await capture.stop()
            await finalStatistics?.value
        }
        sessionCleanup = finished
        let previousCleanup = cleanupTask
        cleanupTask = Task {
            await finished.value
            await previousCleanup?.value
        }
        return finished
    }

    private func startInput(for session: SignalingSession) {
        inputOpen = true
        inputTiming.reset()
        lastInputID = nil
        lastHoverID = nil
        highestPostedMouseEventID = nil
        scrollRemainder = .zero
        session.peer.onInput = { [weak self, weak session] event in
            guard let self, let session, self.session === session else { return }
            switch event {
            case .opened:
                logger.notice("Input channel opened")
                inputChannelOpened()
            case .closed:
                logger.notice("WebRTC reported input channel closed classification=unconfirmed")
                inputChannelReady = false
                state = .inputChannelClosed(installationID: controllerInstallationID)
                stopReceivingInput(on: session)
                // Without the input channel the controller can no longer ask for its mode back.
                matchDisplay(nil, for: session)
            case .message(let message):
                logInputDebug("Received type=\(message.typeName) eventID=\(message.eventID)",
                              logger: logger, rollingLog: diagnosticDebugLog)
                enqueueInput(message, on: session)
            case .sessionVideo(let request):
                logger.notice("Session video priority=\(request.priority.rawValue, privacy: .public) paused=\(request.paused, privacy: .public) matchScreen=\(request.matchScreen != nil, privacy: .public)")
                (session.peer as? any HostSessionPeer)?.applySessionVideo(request)
                matchDisplay(request.matchScreen, for: session)
            case .sessionEnded:
                // Arrives over the peer even while the Go service is unreachable. Report the end to the
                // Go service too, now or once signaling recovers, so it releases the session route.
                logger.notice("Controller ended the session over the input channel")
                logInputChannelEnd(.peerEnded)
                _ = finish(.peerEnded, notify: true)
            case .hostVideoDiagnostics, .hostCaptureStatus, .hostGoServiceWarning:
                break
            }
        }
        session.peer.onPointer = { [weak self, weak session] event in
            guard let self, let session, self.session === session, inputOpen else { return }
            switch event {
            case .message(let message):
                guard pressed.isEmpty, case .move(let point) = message.action, let flags = message.modifierFlags,
                      lastHoverID.map({ message.eventID > $0 }) ?? true,
                      let location = displayLocation(for: point, capture: capture),
                      inject(PostedMouseEvent(kind: .move, point: location, flags: flags)) else { return }
                lastHoverID = message.eventID
            case .closed:
                session.peer.onPointer = nil
            case .opened, .hostVideoDiagnostics, .sessionVideo, .hostCaptureStatus, .hostGoServiceWarning, .sessionEnded:
                break
            }
        }
    }

    private func enqueueInput(_ message: InputMessage, on session: SignalingSession) {
        guard inputOpen, message.modifierFlags == nil, message.action != .echo, message.action != .notExecuted,
              lastInputID.map({ message.eventID > $0 }) ?? true else { return }
        lastInputID = message.eventID
        // During an injection retry the last move still positions the next button transition.
        let supersededMove: InputMessage? = if case .move = message.action, case .move? = queuedInput.last?.action {
            queuedInput.removeLast()
        } else {
            nil
        }
        guard queuedInput.count < Self.inputQueueLimit else {
            // Ending the session clears stale transitions and releases held input.
            _ = finish(.networkInterrupted, notify: true)
            return
        }
        if queuedInput.startIndex >= Self.inputQueueLimit {
            // ArraySlice keeps its consumed prefix until the backing array is replaced.
            queuedInput = Array(queuedInput)[...]
        }
        queuedInput.append(message)
        if let supersededMove {
            sendInputResult(InputMessage(supersededMove.eventID, .notExecuted), on: session)
        }
        drainInput(on: session)
    }

    private func drainInput(on session: SignalingSession) {
        guard inputTask == nil else { return }
        inputTask = Task { [weak self, capture] in
            guard let self else { return }
            while inputOpen, let message = queuedInput.popFirst() {
                let startedAt = now()
                let executed = await apply(message, capture: capture)
                let outcome = executed.map { $0 ? "executed" : "not executed" } ?? "no immediate result"
                logInjectionResult(.debug, message.eventID, outcome)
                if executed == true {
                    inputTiming.executed(message.eventID, receivedAt: message.receivedAt,
                                         startedAt: startedAt, injectedAt: now())
                }
                if let executed, inputOpen {
                    sendInputResult(InputMessage(message.eventID, executed ? .echo : .notExecuted), on: session)
                }
            }
            queuedInput = []
            if !inputOpen { await finishInput() }
            inputTask = nil
        }
    }

    private func stopReceivingInput(on session: SignalingSession) {
        guard inputOpen else { return }
        inputOpen = false
        session.peer.onInput = nil
        session.peer.onPointer = nil
        lastHoverID = nil
        queuedInput = []
        inputSendRetry?.cancel()
        inputSendRetry = nil
        pendingInputResults = []
        pendingVideoDiagnostics = nil
        pendingCaptureStatus = nil
        sentGoServiceWarning = false
        deferredReleaseEchoes = []
        drainInput(on: session)
    }

    private func sendInputResult(_ result: InputMessage, on session: SignalingSession) {
        if pendingInputResults.isEmpty, transmitInputResult(result, on: session.peer) { return }
        guard inputOpen else { return }
        pendingInputResults.append(result)
        if pendingInputResults.count == Self.inputResultQueueLimit {
            // The channel may have recovered since the last retry.
            flushPendingInputResults(on: session.peer)
            if pendingInputResults.count == Self.inputResultQueueLimit {
                _ = finish(.networkInterrupted, notify: true)
            }
            return
        }
        retryInputSends(on: session)
    }

    private func retryInputSends(on session: SignalingSession) {
        guard inputSendRetry == nil else { return }
        inputSendRetry = Task { [weak self, weak session] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, let session, self.session === session, inputOpen else { return }
                flushPendingInputResults(on: session.peer)
                flushPendingVideoDiagnostics(on: session.peer)
                flushPendingCaptureStatus(on: session.peer)
                let warningFlushed = flushGoServiceWarning(on: session.peer)
                if pendingInputResults.isEmpty, pendingVideoDiagnostics == nil, pendingCaptureStatus == nil, warningFlushed {
                    inputSendRetry = nil
                    return
                }
            }
        }
    }

    private func flushPendingInputResults(on peer: any SessionPeer) {
        var sentCount = 0
        for result in pendingInputResults {
            let sent = transmitInputResult(result, on: peer)
            guard inputOpen else { return }
            if !sent { break }
            sentCount += 1
        }
        if sentCount > 0 { pendingInputResults.removeFirst(sentCount) }
    }

    private func flushPendingVideoDiagnostics(on peer: any SessionPeer) {
        guard pendingInputResults.isEmpty, let sample = pendingVideoDiagnostics,
              let peer = peer as? any HostSessionPeer, peer.sendVideoDiagnostics(sample) else { return }
        pendingVideoDiagnostics = nil
    }

    private func transmitInputResult(_ result: InputMessage, on peer: any SessionPeer) -> Bool {
        let sent = peer.sendInput(result)
        logInputDebug("sendInput type=\(result.typeName) eventID=\(result.eventID) accepted=\(sent)",
                      logger: logger, rollingLog: diagnosticDebugLog)
        if sent, result.action == .echo { inputTiming.echoSent(result.eventID, at: now()) }
        return sent
    }

    private func finishInput() async {
        _ = await releaseHeldInput()
    }

    private func deferReleaseEcho(_ eventID: UInt64, until completion: ReleaseEchoCompletion) {
        guard inputOpen else { return }
        // The controller only tracks recent unacknowledged input for RTT.
        if deferredReleaseEchoes.count == Self.inputResultQueueLimit {
            deferredReleaseEchoes.removeFirst()
        }
        if deferredReleaseEchoes.startIndex >= Self.inputResultQueueLimit {
            deferredReleaseEchoes = Array(deferredReleaseEchoes)[...]
        }
        deferredReleaseEchoes.append((eventID, completion))
    }

    private func echoCompletedReleases(allReleased: Bool) {
        guard let session, !deferredReleaseEchoes.isEmpty else { return }
        // A newer echo retires earlier input IDs on the controller.
        while inputOpen, let deferred = deferredReleaseEchoes.first {
            switch deferred.completion {
            case .keyUp(let key):
                guard !pressedKeys.contains(key) else { return }
            case .releaseAll:
                guard allReleased else { return }
            }
            deferredReleaseEchoes.removeFirst()
            sendInputResult(InputMessage(deferred.eventID, .echo), on: session)
        }
        deferredReleaseEchoes = []
    }

    private func releaseHeldInput(eventID: UInt64? = nil) async -> Bool {
        updateReleaseRetry(nil)
        abandonPendingMouseReleases()
        let released = await retryRelease { releaseAll() }
        if !released {
            if let eventID { deferReleaseEcho(eventID, until: .releaseAll) }
            updateReleaseRetry(.allInput)
        }
        return released
    }

    private func updateReleaseRetry(_ mode: ReleaseRetryMode?) {
        guard inputReleaseRetry?.mode != mode else { return }
        if case let .background(_, task) = inputReleaseRetry { task.cancel() }
        guard let mode else {
            inputReleaseRetry = nil
            return
        }
        // Permission can recover after the session has already closed.
        let task = Task { [weak self, sleepBeforeReleaseRetry] in
            while !Task.isCancelled {
                await sleepBeforeReleaseRetry(.background, .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                if retryInputRelease(mode) {
                    inputReleaseRetry = nil
                    return
                }
            }
        }
        inputReleaseRetry = .background(mode: mode, task: task)
    }

    // A deferred release is still pending after the short retry.
    private func apply(_ message: InputMessage, capture: (any DisplayCapture)?) async -> Bool? {
        let action = message.action
        let eventID = message.eventID
        if let mode = inputReleaseRetry?.mode, action != .releaseAll {
            let released = retryInputRelease(mode)
            guard inputOpen, released || mode == .mouseReleases else { return false }
            if released { updateReleaseRetry(nil) }
        }
        switch action {
        case .echo, .notExecuted:
            return nil
        case .releaseAll:
            scrollRemainder = .zero
            return await releaseHeldInput(eventID: eventID) ? true : nil
        case let .keyDown(key, repeatKey):
            let held = pressedKeys.contains(key)
            guard held == (repeatKey == true),
                  postKey(key, isDown: true, isRepeat: held) else { return false }
            if !held { pressedKeys.append(key) }
        case .keyUp(let key):
            guard pressedKeys.contains(key) else { return false }
            let released = await retryRelease { releaseKey(key) }
            if released { return true }
            deferReleaseEcho(eventID, until: .keyUp(key))
            abandonPendingMouseReleases()
            updateReleaseRetry(.allInput)
            return nil
        case .move(let point):
            // Like macOS, a drag with several buttons held is a left drag, then a right drag, and only
            // otherwise a drag of the latest middle or side button.
            let held = pressed.filter { !isMouseReleasePending($0.button) }
            if let held = held.first(where: { $0.button == .left }) ?? held.first(where: { $0.button == .right })
                ?? held.last {
                return post(.drag(held.button), at: point, eventID: eventID,
                            clickCount: held.clickCount, capture: capture)
            }
            guard pendingMouseReleases.isEmpty else { return false }
            return post(.move, at: point, eventID: eventID, capture: capture)
        case let .scroll(scroll, point):
            let location = point.flatMap { displayLocation(for: $0, capture: capture) }
            guard point == nil || location != nil else { return false }
            return postScroll(scroll, at: location)
        case let .down(button, count, point):
            guard !isSwitchingDisplay, !pressed.contains(where: { $0.button == button }),
                  post(.down(button), at: point, eventID: eventID,
                       clickCount: count, capture: capture) else { return false }
            pressed.append((button, count))
        case let .up(button, count, point):
            guard pressed.contains(where: { $0.button == button }),
                  !isMouseReleasePending(button) else { return false }
            let release = MouseRelease(eventID: eventID, button: button, clickCount: count,
                                       point: point, flags: modifierFlags())
            if await retryRelease(whileInputOpen: true, { releaseMouse(release, capture: capture) }) {
                return true
            }
            if inputOpen {
                pendingMouseReleases.append(release)
                updateReleaseRetry(.mouseReleases)
            }
            return nil
        }
        return true
    }

    private func post(
        _ kind: PostedMouseEvent.Kind, at point: CGPoint, eventID: UInt64, clickCount: Int = 0,
        flags: CGEventFlags? = nil, capture: (any DisplayCapture)?
    ) -> Bool {
        guard let location = displayLocation(for: point, capture: capture) else { return false }
        guard inject(PostedMouseEvent(kind: kind, point: location, clickCount: clickCount,
                                      flags: flags ?? modifierFlags())) else { return false }
        // A delayed mouse-up can post after a newer drag.
        if highestPostedMouseEventID.map({ $0 < eventID }) ?? true {
            highestPostedMouseEventID = eventID
            lastPoint = location
        }
        return true
    }

    private func displayLocation(for point: CGPoint, capture: (any DisplayCapture)?) -> CGPoint? {
        guard let bounds = capture?.displayBounds, bounds.width >= 1, bounds.height >= 1 else { return nil }
        return CGPoint(x: bounds.minX + min(point.x * bounds.width, bounds.width - 1),
                       y: bounds.minY + min(point.y * bounds.height, bounds.height - 1))
    }

    private func postScroll(_ scroll: ScrollInput, at location: CGPoint?) -> Bool {
        let hasGesturePhase = (scroll.scrollPhase ?? 0) != 0 || (scroll.momentumPhase ?? 0) != 0
        let startsGesture = scroll.scrollPhase == CGScrollPhase.mayBegin.rawValue
            || scroll.scrollPhase == CGScrollPhase.began.rawValue
        let endsGesture = scroll.scrollPhase == CGScrollPhase.cancelled.rawValue
            || scroll.momentumPhase == CGMomentumScrollPhase.end.rawValue
        if startsGesture { scrollRemainder = .zero }

        // Quartz takes whole pixels. Keep the fraction through the gesture and its momentum.
        let pendingFraction = hasGesturePhase ? scrollRemainder : .zero
        let total = SIMD2(scroll.deltaX, scroll.deltaY) + pendingFraction
        if endsGesture { scrollRemainder = .zero }
        guard let x = Int32(exactly: total.x.rounded(.toNearestOrEven)),
              let y = Int32(exactly: total.y.rounded(.toNearestOrEven)),
              injectScroll(PostedScrollEvent(deltaX: x, deltaY: y,
                                             scrollPhase: scroll.scrollPhase, momentumPhase: scroll.momentumPhase,
                                             location: location, flags: modifierFlags())) else { return false }
        if hasGesturePhase, !endsGesture {
            scrollRemainder = total - SIMD2(Double(x), Double(y))
        }
        return true
    }

    private func modifierFlags(releasing key: PhysicalKey? = nil) -> CGEventFlags {
        pressedKeys.reduce(into: []) { flags, held in
            if held != key, let modifier = KeyboardModifier.matching(held) {
                flags.formUnion(modifier.flags)
            }
        }
    }

    private func postKey(_ key: PhysicalKey, isDown: Bool, isRepeat: Bool = false) -> Bool {
        let virtualKey = key.virtualKey
        let auxiliaryKey: UInt16?
        if let native = key.macOSKey {
            auxiliaryKey = native.kind == .auxiliary ? native.value : nil
        } else {
            auxiliaryKey = KeyboardMediaEvent.keyType(for: key.code)
        }
        guard virtualKey != nil || auxiliaryKey != nil else { return false }
        var flags = modifierFlags(releasing: isDown ? nil : key)
        if isDown, let virtualKey, let modifier = KeyboardModifier.matching(virtualKey) {
            flags.formUnion(modifier.flags)
        }
        return injectKey(PostedKeyEvent(code: key.code, virtualKey: virtualKey, auxiliaryKey: auxiliaryKey,
                                        isDown: isDown, isRepeat: isRepeat, flags: flags))
    }

    private func releaseKey(_ key: PhysicalKey) -> Bool {
        guard postKey(key, isDown: false) else { return false }
        pressedKeys.removeAll { $0 == key }
        return true
    }

    private func releaseMouse(_ release: MouseRelease, capture: (any DisplayCapture)?) -> Bool {
        guard post(.up(release.button), at: release.point, eventID: release.eventID, clickCount: release.clickCount,
                   flags: release.flags, capture: capture) else { return false }
        pressed.removeAll { $0.button == release.button }
        return true
    }

    private func isMouseReleasePending(_ button: MouseButton) -> Bool {
        pendingMouseReleases.contains { $0.button == button }
    }

    private func abandonPendingMouseReleases() {
        let abandoned = pendingMouseReleases
        pendingMouseReleases = []
        guard let session else { return }
        for release in abandoned {
            guard inputOpen else { break }
            sendInputResult(InputMessage(release.eventID, .notExecuted), on: session)
        }
    }

    private func retryInputRelease(_ mode: ReleaseRetryMode) -> Bool {
        if mode == .allInput { return releaseAll() }
        for release in pendingMouseReleases {
            guard inputOpen, let session else { return false }
            if releaseMouse(release, capture: capture) {
                pendingMouseReleases.removeAll { $0.button == release.button }
                logInjectionResult(.debug, release.eventID, "executed (background)")
                if inputOpen {
                    sendInputResult(InputMessage(release.eventID, .echo), on: session)
                }
            }
        }
        return pendingMouseReleases.isEmpty
    }

    private func releaseAll() -> Bool {
        for key in pressedKeys.reversed() {
            _ = releaseKey(key)
        }
        // Releasing a button with a held modifier can commit a different drag action.
        if modifierFlags().isEmpty {
            for held in pressed.reversed() {
                if inject(PostedMouseEvent(kind: .up(held.button), point: lastPoint, clickCount: held.clickCount)) {
                    pressed.removeAll { $0.button == held.button }
                }
            }
        }
        let released = pressed.isEmpty && pressedKeys.isEmpty
        echoCompletedReleases(allReleased: released)
        return released
    }

    private func retryRelease(whileInputOpen: Bool = false, _ release: () -> Bool) async -> Bool {
        if release() { return true }
        logger.warning("输入松开失败，正在重试")
        for delay in [20, 40, 80] {
            await sleepBeforeReleaseRetry(.short, .milliseconds(delay))
            // After input closes, teardown releases modifiers before mouse buttons.
            guard !Task.isCancelled, !whileInputOpen || inputOpen else { return false }
            if release() { return true }
        }
        logger.error("重试后仍无法松开输入")
        return false
    }
    private var shouldWaitForScreenCheck: Bool {
        permissions.accessibility && screenCheck != nil
    }

    private func waitForScreenCheck(sessionID: String) async -> Bool {
        let (stream, updates) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        permissionWait = (sessionID, updates)
        defer {
            if permissionWait?.sessionID == sessionID, !Task.isCancelled { permissionWait = nil }
        }
        var iterator = stream.makeAsyncIterator()
        while shouldWaitForScreenCheck {
            guard await iterator.next() != nil, !Task.isCancelled else { return false }
        }
        return !Task.isCancelled
    }

    private func schedulePermissionCheck() {
        guard access.screenRecordingGranted else {
            if permissions.screenRecording != .missing { invalidateScreenCheck() }
            publishPermissions(screenRecording: .missing)
            return
        }

        let screen = permissions.screenRecording == .missing ? .checking : permissions.screenRecording
        publishPermissions(screenRecording: screen)
        guard screen == .checking, screenCheck == nil, captureCheckGeneration != screenCheckGeneration else { return }

        screenCheckGeneration &+= 1
        let generation = screenCheckGeneration
        screenCheck = Task { [weak self, permissionProbe] in
            let outcome: HostPermissions.ScreenRecording
            do {
                try await permissionProbe.checkScreenRecording()
                outcome = .available
            } catch DisplayCaptureError.screenRecordingDenied {
                outcome = .needsRestart
            } catch {
                // Retry a transient capture failure on the next permission check.
                outcome = .checking
            }
            guard !Task.isCancelled else { return }
            self?.finishScreenCheck(outcome, generation: generation)
        }
    }

    private func finishScreenCheck(_ outcome: HostPermissions.ScreenRecording, generation: UInt64) {
        guard generation == screenCheckGeneration else { return }
        screenCheck = nil
        publishPermissions(screenRecording: access.screenRecordingGranted ? outcome : .missing)
        permissionWait?.updates.yield()
    }

    private func invalidateScreenCheck() {
        screenCheckGeneration &+= 1
        screenCheck?.cancel()
        screenCheck = nil
    }

    /// The stream and the permission probe start capture the same way, so a declined stream answers the probe too:
    /// the session row and the permissions row then show one state, during a session as at its start.
    private func recordScreenRecordingDenied() {
        invalidateScreenCheck()
        recordCaptureResult(.needsRestart, generation: screenCheckGeneration)
    }

    private func recordCaptureResult(_ outcome: HostPermissions.ScreenRecording, generation: UInt64) {
        guard generation == screenCheckGeneration else { return }
        if access.screenRecordingGranted {
            publishPermissions(screenRecording: outcome)
        } else {
            schedulePermissionCheck()
        }
    }

    private func publishPermissions(screenRecording: HostPermissions.ScreenRecording) {
        let current = HostPermissions(screenRecording: screenRecording, accessibility: access.accessibilityGranted)
        guard current != permissions else { return }
        if current.accessibility && !permissions.accessibility && !accessibilityResetInProgress {
            accessibilityRecovery = .initial
        }
        permissions = current
        refreshCaptureInterruption(restart: true)
        reportStatus()
        permissionLogger.notice("Host permissions changed screenRecording=\(String(describing: current.screenRecording), privacy: .public) accessibilityGranted=\(current.accessibility, privacy: .public)")
        permissionWait?.updates.yield()
    }

    private func inject(_ event: PostedMouseEvent) -> Bool {
        lastRemoteInputAt = now()
        return postMouse(event)
    }

    private func injectKey(_ event: PostedKeyEvent) -> Bool {
        lastRemoteInputAt = now()
        return postKey(event)
    }

    private func injectScroll(_ event: PostedScrollEvent) -> Bool {
        lastRemoteInputAt = now()
        return postScroll(event)
    }

    /// No session, and the last keyboard or mouse input in the past two minutes came from the Mac mini itself:
    /// later than the last input the host posted for a controller.
    private var localUserActive: Bool {
        guard !state.active, let seconds = secondsSinceLocalInput?(), seconds < Self.localUseWindow else { return false }
        let lastInput = now() - .seconds(seconds)
        return lastRemoteInputAt.map { lastInput > $0 + Self.remoteInputTolerance } ?? true
    }

    /// What the controllers' host cards show before anyone connects (DKS-276).
    private var currentStatus: [HostStatus] {
        var status: [HostStatus] = []
        if localUserActive { status.append(.localUserActive) }
        if screenLock?.isLocked == true { status.append(.screenLocked) }
        switch permissions.screenRecording {
        case .missing, .needsRestart: status.append(.screenRecordingMissing)
        case .checking, .available: break
        }
        if !permissions.accessibility { status.append(.accessibilityMissing) }
        if state.active { status.append(.inSession) }
        if isUpdating { status.append(.updating) }
        return status
    }

    private func startReportingStatus(on connection: any SignalingConnection) {
        guard secondsSinceLocalInput != nil else { return }
        statusReports = (connection, nil, nil)
        reportStatus()
    }

    /// Reports still queued for the closed connection go nowhere else, so the next one only gets fresh ones.
    private func stopReportingStatus() {
        statusReports = nil
    }

    /// Sends the host's state when it changed. A newly registered host leaves out an empty one until there is
    /// something to show.
    private func reportStatus() {
        thumbnails?.conditionsChanged()
        guard let reports = statusReports, !isShuttingDown else { return }
        let status = currentStatus
        guard status != reports.reported ?? [] else { return }
        // Each report waits for the one before on the same connection, so the Go service ends with the latest.
        let report = Task { [connection = reports.connection, previous = reports.last] in
            await previous?.value
            try? await connection.send(SignalingMessage(.hostState(status: status)))
        }
        statusReports = (reports.connection, status, report)
    }
}

// MARK: - Screen thumbnails for the controllers' host cards (DKS-515)

extension HostSessionEngine {
    /// Turns 「向控制端显示屏幕缩略图」 on or off. Off tells the Go service at once to show no thumbnail.
    public func setShowsThumbnails(_ shows: Bool) {
        guard let thumbnails else { return }
        thumbnails.setEnabled(shows)
        showsThumbnails = thumbnails.enabled
    }

    /// Turns 「也给分享码使用者看缩略图」 on or off. Off tells the Go service at once to take the thumbnail back from the
    /// controllers there with a share code.
    public func setShowsThumbnailsToShareCodeUsers(_ shows: Bool) {
        guard let thumbnails else { return }
        thumbnails.setShowsToShareCodeUsers(shows)
        showsThumbnailsToShareCodeUsers = thumbnails.showsToShareCodeUsers
    }

    /// The host takes thumbnails only without a session, so they never touch a session's capture, and only while it
    /// can show the screen: screen recording works and the screen is not locked.
    fileprivate var mayCaptureThumbnail: Bool {
        !isShuttingDown && !state.active && session == nil && admission == nil &&
            permissions.screenRecording == .available && screenLock?.isLocked != true
    }
}
