import AppKit
import Observation
import OSLog
import RemoteCore

public enum ControllerMouseEvent {
    case move
    case drag
    case down(MouseButton, Int)
    case up(MouseButton, Int)
    case scroll(ScrollInput)
}

public extension ControllerMouseEvent {
    /// The press or release an AppKit mouse button event forwards; nil for other events and for buttons past the fifth.
    init?(buttonEvent event: NSEvent) {
        let (button, isDown): (MouseButton?, Bool) = switch event.type {
        case .leftMouseDown: (.left, true)
        case .leftMouseUp: (.left, false)
        case .rightMouseDown: (.right, true)
        case .rightMouseUp: (.right, false)
        case .otherMouseDown: (MouseButton(otherButtonNumber: event.buttonNumber), true)
        case .otherMouseUp: (MouseButton(otherButtonNumber: event.buttonNumber), false)
        default: (nil, false)
        }
        guard let button else { return nil }
        self = isDown ? .down(button, event.clickCount) : .up(button, event.clickCount)
    }
}

public extension MouseButton {
    /// The button of an AppKit `otherMouse` event: the middle or a side button, never left or right.
    init?(otherButtonNumber number: Int) {
        guard let button = MouseButton(buttonNumber: number), button != .left, button != .right else { return nil }
        self = button
    }
}

enum MouseInputDropReason: String {
    case noPicture, windowNotKey, applicationInactive, localControl, outsidePicture, fileDrag
    case inputUnavailable, invalidClickCount, duplicateDown, unmatchedUp
}

@MainActor @Observable public final class ControllerSessionEngine {
    private static let hostHistoryKey = "controllerHostHistory"
    private let hostHistoryDefaults: UserDefaults?
    private let wallClock: () -> Date
    private var hostHistory: [String: ControllerHostActivity]

    public private(set) var hosts: [Device] = []
    /// The last host list of this sign-in on this Go service. It outlives the connection, so the main window keeps
    /// the hosts while the Go service is out of reach (DKS-543).
    private var lastHostList: [Device] = []
    /// The hosts the main window lists: the Go service's list, or while it is out of reach the last one it sent,
    /// so the hosts do not seem gone. Signing out, another account or another Go service forgets them.
    public var listedHosts: [Device] { signalingReady ? hosts : lastHostList }
    /// The listed hosts come from a connection that was lost: the cards are greyed out and 「连接」 waits.
    public var listedHostsAreStale: Bool { !signalingReady && !lastHostList.isEmpty }
    /// What the main window shows instead of host cards; nil while it lists hosts. Only a list the Go service
    /// sent says there are none.
    public var hostListEmptyState: HostListEmptyState? {
        guard listedHosts.isEmpty else { return nil }
        return signalingReady ? .noHosts : .waitingForGoService
    }
    public func hostActivity(for host: Device) -> ControllerHostActivity {
        hostHistory[host.installationID, default: ControllerHostActivity()]
    }
    /// The labels the host's card shows next to its online state (DKS-276).
    /// None on a card kept from a lost connection: what the host reported then may no longer hold (DKS-543).
    public func hostCardStatus(for host: Device) -> [HostCardStatus] {
        listedHostsAreStale ? [] : host.cardStatus(viewedBy: installationID)
    }
    /// The latest screen thumbnail of each online host the Go service sent on this connection (DKS-515).
    private var hostThumbnails: [String: HostThumbnail] = [:]
    /// What the top of the host's card shows.
    public func hostPreview(for host: Device) -> HostCardPreview {
        HostCardPreview(host: host, thumbnail: hostThumbnails[host.installationID])
    }

    public private(set) var serverStatus = ServerConnectionStatus.reconnecting {
        didSet {
            if case let .failed(failure) = serverStatus, let registeredCredential,
               registeredCredential != mainWindowCredential {
                startupFailure = StartupFailure(credential: registeredCredential, failure: failure)
            }
        }
    }
    /// The device credential that registered and opened the main window (DKS-509).
    private var mainWindowCredential: String?
    private struct StartupFailure {
        let credential: String
        let failure: ServerConnectionFailure
    }
    /// Why the latest registration with this credential failed before the main window opened. It stays while
    /// the controller tries again by itself, so the sign-in window does not flicker between attempts.
    private var startupFailure: StartupFailure?
    /// Which window the controller shows. A controller without an account sign-in (tests) is always ready.
    public var startupPhase: ControllerStartupPhase {
        guard let account else { return .ready }
        guard let credential = account.credential?.credential else { return .signIn }
        if credential == mainWindowCredential { return .ready }
        if let startupFailure, startupFailure.credential == credential { return .failed(startupFailure.failure) }
        return .connecting
    }
    public var hostPermissionError: String? {
        guard case let .disconnected(reason) = state else { return nil }
        return switch reason {
        // What to do happens on the Mac mini, in the host window (DKS-543).
        case .hostPermissionsMissing: "主机缺少屏幕录制和辅助功能权限。请在 Mac mini 上打开主机窗口授权，若已授权，请在那里重启主机。"
        case .hostScreenRecordingMissing: "主机屏幕录制不可用。请在 Mac mini 上打开主机窗口授权，若已授权，请在那里重启主机。"
        case .hostAccessibilityMissing: "主机缺少辅助功能权限。请在 Mac mini 上打开主机窗口授权。"
        default: nil
        }
    }
    /// What the session window shows once its session is over, with what to do next (DKS-543); nil during a
    /// session and before the first request, when there is no session window.
    ///
    /// Every state outside a session has it, `.idle` too (DKS-601): a restored session that the host going offline
    /// interrupts leaves the controller `.idle`, so the host list shows no error for a session nobody saw. Its window
    /// is not open then, but should it be, it offers 「关闭窗口」 and 「重新连接」 like any ended session instead of a
    /// line of text.
    public var sessionEndScreen: SessionEndScreen? {
        guard !state.active, let requestedHost else { return nil }
        // The controller is `.idle` after a request only once the host went offline during a restore.
        let title = state == .idle ? SessionState.disconnected(.hostOffline).label : stateLabel
        let hostID = requestedHost.installationID
        let listedHost = hosts.first { $0.installationID == hostID }
        if signalingReady, listedHost == nil || isRemovingSharedHost(hostID) {
            let detail = listedHost == nil ? "这台主机已不再可用。" : "正在移除这台主机…"
            return SessionEndScreen(title: title, detail: detail, reconnect: .unavailable)
        }
        if let hostPermissionError {
            // Connecting again fails the same way until someone grants the permission on the Mac mini.
            return SessionEndScreen(title: "无法开始会话", detail: hostPermissionError, reconnect: nil)
        }
        let host = listedHost?.online == true ? listedHost : nil
        if signalingReady, let host, !hostCardStatus(for: host).contains(where: \.blocksConnecting) {
            return SessionEndScreen(title: title, detail: nil, reconnect: .available)
        }
        // Only an update blocks an online host (DKS-504); offline, the host may be installing one too.
        let detail = if !signalingReady {
            "连上 Go 服务后才能重新连接。"
        } else if state == .disconnected(.hostUpdating) || host != nil {
            "主机装好更新后会自动重新上线，之后可以重新连接。"
        } else {
            "Mac mini 重新上线后才能重新连接。"
        }
        return SessionEndScreen(title: title, detail: detail, reconnect: .unavailable)
    }

    /// 「重新连接」 in the session window of an ended session: asks the same host for a new session, in the same
    /// window. False when it cannot now, as `sessionEndScreen` says.
    public func reconnectEndedSession() async throws -> Bool {
        guard sessionEndScreen?.reconnect == .available, let id = requestedHost?.installationID,
              let host = onlineHost(withID: id) else { return false }
        return try await requestSession(with: host)
    }
    /// Why the host sends no new pictures while the session continues; nil while capture works.
    public private(set) var hostCaptureInterruption: HostCaptureInterruption?
    /// A change of the shared display made on the Mac mini, while the host restarts capture for it (DKS-272).
    public private(set) var hostDisplayChange: HostDisplayChange?
    private let access: any ControllerPermissionAccess
    @ObservationIgnored private var permissionMonitor: Task<Void, Never>?
    public private(set) var accessibilityGranted: Bool
    private var accessibilityRecovery = AccessibilityRecovery.initial
    private var unverifiedAccessibilityGrant = false
    /// 「授权」 was pressed in this run of the controller (DKS-544).
    private var accessibilityAuthorizationRequested = false
    public var accessibilityStatus: PermissionStatus { accessibilityGranted ? .enabled : .disabled }
    public var accessibilityResetInProgress: Bool { accessibilityRecovery == .resetting }
    public var accessibilityResetResult: AccessibilityResetResult? { accessibilityRecovery.result }
    public var accessibilityActions: [PermissionAction] {
        accessibilityRecovery.actions(granted: accessibilityGranted, captureFailed: keyboardTapState == .failed)
    }
    /// What the main window's permission banner offers (DKS-544): at first only 「授权」; 「重置并重新授权」 joins it
    /// once 「授权」 was pressed and accessibility is still off. A grant that does not let the keyboard capture work
    /// offers the reset at once, as `accessibilityActions` does.
    public var accessibilityActionsOutsideSession: [PermissionAction] {
        guard !accessibilityGranted, !accessibilityAuthorizationRequested else { return accessibilityActions }
        return accessibilityActions.filter { $0 != .resetAccessibility }
    }

    public func requestAccessibility() {
        guard !accessibilityGranted, !accessibilityResetInProgress else { return }
        accessibilityAuthorizationRequested = true
        accessibilityRecovery = .initial
        access.requestAuthorization()
        access.openSettings(PrivacySettings.accessibility.url)
        refreshAccessibility()
    }

    public func resetAccessibility() async {
        guard !accessibilityResetInProgress, accessibilityActions.contains(.resetAccessibility) else { return }
        accessibilityRecovery = .resetting
        stopKeyboardTap(releaseIfCapturing: true)
        let result = await access.resetAccessibility()
        accessibilityRecovery = .finished(result)
        if result == .reset { access.requestAuthorization() }
        access.openSettings(PrivacySettings.accessibility.url)
        refreshAccessibility()
    }

    private func refreshAccessibility() {
        guard !accessibilityResetInProgress else { return }
        let granted = access.accessibilityGranted
        if accessibilityGranted != granted {
            accessibilityGranted = granted
            unverifiedAccessibilityGrant = granted
            if granted, accessibilityRecovery.result != .reset { accessibilityRecovery = .initial }
        }
        if granted {
            startKeyboardTap()
        } else if keyboardCaptureAvailable {
            stopKeyboardTap(releaseIfCapturing: true)
        }
    }

    private var pointerOverVideo = false
    private var currentCursor: NSCursor?
    @ObservationIgnored private var cursorImages = CursorImages()

    public var videoCursor: NSCursor? { pointerOverVideo ? currentCursor : nil }

    public func setPointerOverVideo(_ inside: Bool) { pointerOverVideo = inside }

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    private let inputLogger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "input")
    private let diagnosticDebugLog: RollingDebugLog?
    public private(set) var state = SessionState.idle {
        didSet {
            if state.active { sessionEndedByUser = false }
            updateDisplaySleep()
            if case let .disconnected(reason) = state, state != oldValue {
                // Diagnostics exports and `scripts/soak.sh` read the reason codes from here (DKS-273).
                sessionLogger.notice("Session ended reason=\(reason.rawValue, privacy: .public)")
            }
        }
    }
    private let sessionLogger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "session")
    /// The user ended the current or last session here, including by removing its shared host.
    /// The host and the Go service still hear `peerEnded`; only the windows say who ended it (DKS-541).
    private var sessionEndedByUser = false

    /// The session state as the main and session windows show it: a session the user ended reads「你断开了会话」
    /// (DKS-541). A host that ends one for an update says so itself with `hostUpdating` (DKS-595).
    public var stateLabel: String {
        if sessionEndedByUser, case .disconnected = state { return "你断开了会话" }
        return state.label
    }
    public var name: String
    private let installationID: String
    private let makePeer: MakeControllerPeer
    private let makeConnection: (String) -> (any SignalingConnection)?
    private var address: String?
    /// The account sign-in. The controller registers with the device credential of its sign-in.
    private let account: AccountSignIn?
    /// The credential the current connection registers with; `nil` before the controller signs in.
    private var registeredCredential: String?
    /// The share codes this sign-in added hosts of other accounts with (DKS-508), sent again after each registration.
    private let sharedHostCodes: (any ShareCodeStorage<SharedHostCodes>)?
    /// Why the last share code did not work, or why a shared host went away; `nil` when there is nothing to say.
    public private(set) var shareCodeNotice: String?
    /// Share codes sent and not answered yet.
    public private(set) var pendingShareCodes: Set<String> = []
    /// Shared hosts whose removal is in progress on the current signaling connection.
    private var removingSharedHostIDs: Set<String> = []
    func isRemovingSharedHost(_ hostID: String) -> Bool { removingSharedHostIDs.contains(hostID) }

    private var selectedHostBeingRemoved: String? {
        selectedHostID.flatMap { isRemovingSharedHost($0) ? $0 : nil }
    }
    private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var closingConnection: Task<Void, Never>?
    @ObservationIgnored private var lastReplacementAt: ContinuousClock.Instant?
    private var socket: (any SignalingConnection)?
    private var signalingReady = false
    private var isShuttingDown = false
    private var sessionEstablishedAt: ContinuousClock.Instant?
    private var pendingSessionEnd: SessionResume?
    private enum ReconnectReason: String {
        case signalingLost, signalingReplaced, remoteSessionInterrupted, negotiationFailed
        case iceDisconnectedTimeout, iceFailed, peerFailed, networkPathChanged
    }
    private let logSessionReconnect: @MainActor (String) -> Void
    private struct Reconnection {
        let startedAt: ContinuousClock.Instant
        let sessionEstablishedAt: ContinuousClock.Instant
        var attemptDeadline: ContinuousClock.Instant?
        var sessionIDs: Set<String> = []
        var sessionIDToEnd: String?
        var awaitingSessionReply = false
        var path: SessionState?
        /// The Go service answered the latest request with 「主机不在线」.
        var hostOffline = false
    }
    private var reconnection: Reconnection?
    @ObservationIgnored private var priorSessionIDsUntilInput: Set<String> = []
    public var reconnectStartedAt: ContinuousClock.Instant? { reconnection?.startedAt }
    private var activeReconnectDeadline: ContinuousClock.Instant? {
        guard let deadline = reconnection?.attemptDeadline, now() < deadline else { return nil }
        return deadline
    }
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    @ObservationIgnored private var iceDisconnection: Task<Void, Never>?
    public private(set) var isNetworkUnstable = false
    @ObservationIgnored private var reconnectTimer: Task<Void, Never>?
    @ObservationIgnored private var reconnectSend: Task<Void, Never>?
    private static let reconnectLimit: Duration = .seconds(60)
    private static let registrationLimit: Duration = .seconds(8)
    private static let replacementRetryWindow: Duration = .seconds(10)
    private var selectedHostID: String?
    private var lastConnectedHostID: String?
    private var resumeHostID: String?
    private enum SessionRestore: Equatable { case requested, ready, interrupted(hostID: String) }
    private var sessionRestore: SessionRestore?
    public var sessionHostID: String? { state.active ? selectedHostID : nil }
    /// The host the session window is for, named as the host list names it now (DKS-545): the window's title is the
    /// host's name before the session started, after it ended, and while the Go service is away. 「重新连接」 asks this
    /// host again (DKS-543). Each request sets it and nothing clears it, not even signing out: the session window
    /// closes with the sign-in, and the next request sets it again (DKS-601).
    public var sessionWindowHostName: String? {
        guard let requestedHost else { return nil }
        return listedHosts.first { $0.installationID == requestedHost.installationID }?.name ?? requestedHost.name
    }
    private var requestedHost: Device?
    public var hasRestoredSessionWindowRequest: Bool { sessionRestore == .ready }
    private var session: SignalingSession?
    private let clipboard: (any Clipboard)?
    /// Where received files go and when sending asks first. A change applies from the next session.
    @ObservationIgnored public var fileTransfers: FileTransferConfiguration?
    private let transferSleep: TransferSleep
    public private(set) var clipboardSyncEnabled: Bool
    public private(set) var clipboardSyncStatus: ClipboardSyncStatus = .unavailable
    public let transferPresentation: TransferPresentation
    public var clipboardNotice: String? { transferPresentation.notice }
    private let saveClipboardSyncPreference: (Bool) -> Void
    @ObservationIgnored private var previousVideoStatistics: PeerStatistics.InboundVideo?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var statsReportTask: Task<Void, Never>?
    @ObservationIgnored private var hostVideoSample: (sample: HostVideoDiagnostics, receivedAt: ContinuousClock.Instant)?
    private let renderIntervalSeconds: @MainActor () -> Double?
    private let logVideoDiagnostics: @MainActor (String) -> Void
    public private(set) var sessionStatistics: ControllerSessionStatistics?
    private var lastSessionDiagnosticsText: String?
    private var inputEchoRTTAtChannelClose: InputEchoRTT?
    public var sessionDiagnosticsText: String? {
        sessionStatistics?.diagnosticsText(inputEchoRTT: inputEchoRTT ?? inputEchoRTTAtChannelClose)
            ?? (session == nil ? lastSessionDiagnosticsText : "本次会话暂无统计。")
    }
    private enum InputChannelState { case connecting, open, closed }
    private var inputChannelState = InputChannelState.closed
    private var reconnectInputResetPending = false
    private var inputSuspendedForReconnect: Bool { reconnection != nil || reconnectInputResetPending }
    private var openPointerPeer: (any ControllerSessionPeer)? {
        guard inputChannelState != .closed, let peer = session?.peer as? any ControllerSessionPeer,
              peer.isPointerChannelOpen else { return nil }
        return peer
    }
    private var pendingMove: (point: CGPoint, hoverFlags: CGEventFlags?)?
    private var nextHoverID: UInt64 = 1
    private var orderedInput: ArraySlice<InputMessage.Action> = []
    private var inputRetry: Task<Void, Never>?
    private var inputSendBlockedAt: ContinuousClock.Instant?
    private var releaseRetryDelay: Duration = .milliseconds(50)
    private var localButtons: Set<MouseButton> = []
    private var nextInputID: UInt64 = 1
    @ObservationIgnored private var shutdownRelease: (eventID: UInt64, completion: AsyncStream<Void>.Continuation)?
    @ObservationIgnored private var shutdownSessionEnd: AsyncStream<Void>.Continuation?
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var inputEchoes = InputEchoTracker()
    public var inputEchoRTT: InputEchoRTT? { inputEchoes.summary(at: now()) }
    /// Each round trip behind `inputEchoRTT`, for the latency tests' percentiles.
    var inputEchoRoundTrips: [Duration] { inputEchoes.roundTrips(at: now()) }
    private let keyboard: any KeyboardEventTap
    private var windowFocused = false
    private var pictureReady = false
    private var keyboardCapturePreferred: Bool
    private let saveKeyboardCapturePreference: (Bool) -> Void
    private var captureSuspended = false
    private enum CapturedKey: Equatable {
        case forwarded, suppressUntilKeyUp
        /// A held modifier released on the host while a key mapping row sends another chord.
        case liftedForRemap
        case remapped(pressed: [PhysicalKey], lifted: [PhysicalKey])
    }
    private var capturedKeys: [PhysicalKey: CapturedKey] = [:]
    private enum KeyboardTapState { case stopped, running, failed }
    private var keyboardTapState = KeyboardTapState.stopped

    /// What the diagnostics export writes about the controller in `app.txt`: its permissions, keyboard capture and the
    /// test switches of `preferences`, such as `ForceTURNRelay` (DKS-595, DKS-601).
    public func diagnosticAppStatus(preferences: ControllerPreferences) -> [String] {
        ["辅助功能：\(accessibilityStatus.label)", "键盘捕获：\(keyboardCaptureStatus.label)"] + preferences.diagnosticLines
    }

    public var keyboardCaptureStatus: PermissionStatus {
        switch keyboardTapState {
        case .stopped: session == nil ? .sessionOnly : .disabled
        case .running: .enabled
        case .failed: .captureFailed
        }
    }
    public var keyboardCaptureNeedsRestart: Bool {
        keyboardTapState == .failed && accessibilityGranted &&
            (unverifiedAccessibilityGrant || accessibilityResetResult == .reset)
    }
    public var keyboardCaptureAvailable: Bool { keyboardTapState == .running }
    public var keyboardCaptureActive: Bool { keyboardCaptureAvailable && keyboardCapturePreferred && !captureSuspended }
    public var automaticKeyboardCapture: Bool { keyboardCapturePreferred }

    public var sessionSettings: ControllerSessionSettings {
        didSet {
            updateDisplaySleep()
            sendVideoRequest()
        }
    }
    private let displaySleep: any DisplaySleepPrevention
    private var holdsDisplaySleep = false
    public private(set) var videoPriority: SessionVideoPriority
    private let saveVideoPriority: (SessionVideoPriority) -> Void
    private var sessionWindowVisible = true
    /// Space switches and Mission Control hide the window briefly; only a window that stays hidden pauses.
    private static let hiddenPictureDelay: Duration = .milliseconds(500)
    private var sessionWindowStaysHidden = false
    @ObservationIgnored private var hiddenPictureTimer: Task<Void, Never>?
    /// The session window stays hidden, so the controller stops drawing the picture and asks the host to pause.
    public var isVideoPaused: Bool { sessionSettings.pausesHiddenVideo && sessionWindowStaysHidden && session != nil }
    @ObservationIgnored private var sentVideoRequest: SessionVideoRequest?
    /// The area the picture fills while the session window is in full screen.
    @ObservationIgnored private var fullScreenPicture: ControllerScreen?
    @ObservationIgnored private var videoRequestRetry: Task<Void, Never>?

    /// Sets whether keyboard capture starts automatically in the next session window focus.
    public func setAutomaticKeyboardCapture(_ enabled: Bool) {
        guard keyboardCapturePreferred != enabled else { return }
        keyboardCapturePreferred = enabled
        saveKeyboardCapturePreference(enabled)
        if !enabled, keyboardCaptureAvailable { releaseInput() }
    }

    public func setVideoPriority(_ priority: SessionVideoPriority) {
        guard priority != videoPriority else { return }
        videoPriority = priority
        saveVideoPriority(priority)
        sendVideoRequest()
    }

    /// Reports whether the session window can be seen: not minimized and not fully covered.
    public func setSessionWindowVisible(_ visible: Bool) {
        guard sessionWindowVisible != visible else { return }
        sessionWindowVisible = visible
        hiddenPictureTimer?.cancel()
        hiddenPictureTimer = nil
        guard !visible else {
            sessionWindowStaysHidden = false
            sendVideoRequest()
            return
        }
        let deadline = now() + Self.hiddenPictureDelay
        hiddenPictureTimer = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard let self, !Task.isCancelled, !sessionWindowVisible else { return }
            hiddenPictureTimer = nil
            sessionWindowStaysHidden = true
            sendVideoRequest()
        }
    }

    /// Reports the area the picture fills in full screen, or `nil` when the session window leaves full screen.
    public func setFullScreenPicture(_ screen: ControllerScreen?) {
        guard fullScreenPicture != screen else { return }
        fullScreenPicture = screen
        sendVideoRequest()
    }

    private func sendVideoRequest() {
        guard inputChannelState == .open, let peer = session?.peer as? any ControllerSessionPeer else { return }
        let matchScreen = sessionSettings.matchesHostResolutionInFullScreen ? fullScreenPicture : nil
        let request = SessionVideoRequest(priority: videoPriority, paused: isVideoPaused, matchScreen: matchScreen)
        guard request != sentVideoRequest else { return }
        if peer.sendSessionVideo(request) {
            sentVideoRequest = request
            videoRequestRetry?.cancel()
            videoRequestRetry = nil
            return
        }
        guard videoRequestRetry == nil else { return }
        videoRequestRetry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            videoRequestRetry = nil
            sendVideoRequest()
        }
    }

    private func updateDisplaySleep() {
        let shouldHold = state.active && sessionSettings.preventsDisplaySleep
        guard shouldHold != holdsDisplaySleep else { return }
        holdsDisplaySleep = shouldHold
        if shouldHold { displaySleep.hold() } else { displaySleep.release() }
    }

    public enum SessionKeyboardControl {
        case authorizationRequired, resetting, waiting, captureFailed, forwarding, forwardingOff
    }

    public var sessionKeyboardControl: SessionKeyboardControl {
        if accessibilityResetInProgress { return .resetting }
        if !accessibilityGranted { return .authorizationRequired }
        switch keyboardTapState {
        case .stopped: return .waiting
        case .failed: return .captureFailed
        case .running: return keyboardCaptureActive ? .forwarding : .forwardingOff
        }
    }

    public func activateSessionKeyboardControl(showPermissions: () -> Void) {
        switch sessionKeyboardControl {
        case .authorizationRequired: requestAccessibility()
        case .waiting, .captureFailed: showPermissions()
        case .forwarding: setKeyboardCapture(false)
        case .forwardingOff: setKeyboardCapture(true)
        case .resetting: break
        }
    }

    public func setSessionWindowFocused(_ focused: Bool) {
        guard windowFocused != focused else { return }
        windowFocused = focused
        if focused {
            session?.clipboardTransfer?.checkClipboard()
            captureSuspended = false
            refreshAccessibility()
        } else {
            stopKeyboardTap()
            releaseInput()
        }
    }

    public func setSessionPictureReady(_ ready: Bool) {
        guard pictureReady != ready else { return }
        pictureReady = ready
        if ready {
            if let reconnection {
                guard session != nil, activeReconnectDeadline != nil else { return }
                reconnectInputResetPending = true
                if inputChannelState != .open { priorSessionIDsUntilInput = reconnection.sessionIDs }
                markSessionEstablished()
                let recovery = reconnection.startedAt.duration(to: now()).components
                let seconds = Double(recovery.seconds) + Double(recovery.attoseconds) / 1e18
                logSessionReconnect("Session reconnect recovered after=\(String(format: "%.1f", seconds))s")
                stopReconnecting()
                state = reconnection.path ?? .connecting
                flushOrderedInput()
            } else if session != nil {
                markSessionEstablished()
            }
            startKeyboardTap()
        } else if keyboardCaptureAvailable {
            stopKeyboardTap(releaseIfCapturing: true)
        }
    }

    public func setKeyboardCapture(_ enabled: Bool) {
        guard keyboardCaptureAvailable, enabled != keyboardCaptureActive else { return }
        captureSuspended = false
        if keyboardCapturePreferred != enabled {
            keyboardCapturePreferred = enabled
            saveKeyboardCapturePreference(enabled)
        }
        if !enabled { releaseInput() }
    }

    public var canSendShortcuts: Bool {
        inputChannelState == .open && !inputSuspendedForReconnect && !isShuttingDown
    }

    public func canSendShortcut(_ shortcut: SessionShortcut) -> Bool {
        canSendShortcuts && capturedKeys[shortcut.chord.key] != .forwarded
    }

    public func sendShortcut(_ shortcut: SessionShortcut) {
        guard canSendShortcut(shortcut) else { return }
        let (modifiers, key) = shortcut.chord
        // Some system shortcuts complete only when their modifiers are released.
        // Send the entire chord between releasing and restoring the held modifiers.
        let heldModifiers = capturedKeys.keys.filter {
            capturedKeys[$0] == .forwarded && KeyboardModifier.matching($0) != nil
        }.sorted { $0.code < $1.code }
        let keys = modifiers + [key]
        let releaseHeld = heldModifiers.map { InputMessage.Action.keyUp($0) }
        let pressShortcut = keys.map { InputMessage.Action.keyDown($0) }
        let releaseShortcut = keys.reversed().map { InputMessage.Action.keyUp($0) }
        let restoreHeld = heldModifiers.reversed().map { InputMessage.Action.keyDown($0) }
        enqueueOrderedInput(releaseHeld + pressShortcut + releaseShortcut + restoreHeld)
    }

    public func cancelFileTransfer(_ id: UUID) {
        session?.clipboardTransfer?.cancelFileTransfer(id)
    }

    public enum FileDrag: Equatable {
        case copy, copyUnavailable

        fileprivate init(allowsCopy: Bool) {
            self = allowsCopy ? .copy : .copyUnavailable
        }
    }

    public private(set) var fileDrag: FileDrag?
    public var isFileDragTargeted: Bool { fileDrag != nil }

    public func beginFileDrag(allowsCopy: Bool = true) -> Bool {
        guard !isShuttingDown, session?.clipboardTransfer?.canSendFileDrop == true else { return false }
        let wasTargeted = isFileDragTargeted
        fileDrag = FileDrag(allowsCopy: allowsCopy)
        guard !wasTargeted else { return true }
        pendingMove = nil
        // A queued mouse-up may be the only release for a down the host already received.
        if !localButtons.isEmpty || orderedInput.contains(where: { action in
            switch action {
            case .move, .down, .up, .scroll: true
            default: false
            }
        }) {
            releaseInput()
        }
        return true
    }

    public func updateFileDrag(allowsCopy: Bool) -> Bool {
        guard isFileDragTargeted else { return false }
        let operation = FileDrag(allowsCopy: allowsCopy)
        if fileDrag != operation { fileDrag = operation }
        return allowsCopy
    }

    public func cancelFileDrag() {
        fileDrag = nil
    }

    public func dropFiles(_ urls: [URL]) -> Bool {
        guard let fileDrag else { return false }
        cancelFileDrag()
        guard fileDrag == .copy else { return false }
        return session?.clipboardTransfer?.sendFileDrop(urls) == true
    }

    public func setClipboardSyncEnabled(_ enabled: Bool) {
        guard enabled != clipboardSyncEnabled else { return }
        clipboardSyncEnabled = enabled
        session?.clipboardTransfer?.setEnabled(enabled)
        saveClipboardSyncPreference(enabled)
    }

    private func startKeyboardTap() {
        guard !isShuttingDown, !inputSuspendedForReconnect, windowFocused, pictureReady, inputChannelState == .open,
              !keyboardCaptureAvailable, accessibilityGranted, !accessibilityResetInProgress,
              orderedInput.first != .releaseAll else { return }
        let started = keyboard.start(
            receiving: { [weak self] event in self?.receiveKey(event) ?? false },
            interrupted: { [weak self] reason in
                guard let self, keyboardCaptureAvailable else { return }
                logKeyboardTap(reason.rawValue)
                let wasCapturing = keyboardCaptureActive
                captureSuspended = true
                stopKeyboardTap()
                if wasCapturing {
                    releaseInput()
                } else {
                    startKeyboardTap()
                }
            }
        )
        keyboardTapState = started ? .running : .failed
        logKeyboardTap(started ? "started" : "creationFailed")
        if started {
            accessibilityRecovery = .initial
            unverifiedAccessibilityGrant = false
        }
    }

    private func stopKeyboardTap(releaseIfCapturing: Bool = false) {
        let shouldRelease = releaseIfCapturing && keyboardCaptureActive
        if keyboardCaptureAvailable {
            keyboardTapState = .stopped
            logKeyboardTap("stopped")
        }
        capturedKeys.removeAll()
        keyboard.stop()
        if shouldRelease { releaseInput() }
    }

    private func logKeyboardTap(_ event: String) {
        inputLogger.notice("Keyboard event tap \(event, privacy: .public) accessibilityGranted=\(self.accessibilityGranted, privacy: .public) windowFocused=\(self.windowFocused, privacy: .public) pictureReady=\(self.pictureReady, privacy: .public) inputChannelState=\(String(describing: self.inputChannelState), privacy: .public)")
    }

    @ObservationIgnored public var handleSessionShortcut: (SessionLocalShortcut) -> Bool = { _ in false }

    private func receiveKey(_ event: ControllerKeyEvent) -> Bool {
        guard keyboardCaptureAvailable else { return false }
        guard let key = event.key else { return keyboardCaptureActive }
        if !event.isDown {
            guard let captured = capturedKeys.removeValue(forKey: key) else { return false }
            switch captured {
            case .forwarded:
                enqueueOrderedInput(.keyUp(key))
            case let .remapped(pressed, lifted):
                let restored = lifted.filter { capturedKeys[$0] == .liftedForRemap }
                for modifier in restored { capturedKeys[modifier] = .forwarded }
                enqueueOrderedInput(pressed.reversed().map { .keyUp($0) } + restored.map { .keyDown($0) })
            case .suppressUntilKeyUp, .liftedForRemap:
                break
            }
            return true
        }
        if key.code == "Escape", event.hasCaptureShortcutModifiers {
            if !event.isRepeat, capturedKeys[key] == nil {
                capturedKeys[key] = .suppressUntilKeyUp
                setKeyboardCapture(!keyboardCaptureActive)
            }
            return true
        }
        if key.code == "Escape", isFileDragTargeted { return false }
        if let captured = capturedKeys[key] {
            guard event.isRepeat else { return true }
            if captured == .forwarded {
                enqueueOrderedInput(.keyDown(key, repeatKey: true))
            } else if case let .remapped(pressed, _) = captured, let mapped = pressed.last {
                enqueueOrderedInput(.keyDown(mapped, repeatKey: true))
            }
            return true
        }
        if let shortcut = event.sessionShortcut, !event.isRepeat, handleSessionShortcut(shortcut) {
            capturedKeys[key] = .suppressUntilKeyUp
            return true
        }

        guard keyboardCaptureActive else { return false }
        guard !event.isRepeat else { return true }
        let modifiers = KeyChord.Modifiers(flags: capturedModifierFlags())
        if let remap = sessionSettings.keyRemaps.first(where: {
            $0.isEnabled && $0.local.key == key.code && $0.local.modifiers == modifiers
        }) {
            let lifted = capturedKeys.keys.filter {
                capturedKeys[$0] == .forwarded && KeyboardModifier.matching($0) != nil
            }.sorted { $0.code < $1.code }
            let pressed = remap.remote.modifierKeys + [PhysicalKey(remap.remote.key)]
            for modifier in lifted { capturedKeys[modifier] = .liftedForRemap }
            capturedKeys[key] = .remapped(pressed: pressed, lifted: lifted)
            enqueueOrderedInput(lifted.map { .keyUp($0) } + pressed.map { .keyDown($0) })
            return true
        }
        // macOS handles a system shortcut the settings keep local, such as ⌘Tab.
        if !sessionSettings.sendsSystemShortcuts, SessionShortcut.isSystemShortcut(modifiers, key) { return false }
        capturedKeys[key] = .forwarded
        enqueueOrderedInput(.keyDown(key))
        return true
    }

    public static func pictureRect(in viewport: CGSize, aspectRatio: CGFloat) -> CGRect {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0, aspectRatio.isFinite, aspectRatio > 0 else { return .zero }

        let width = min(viewport.width, viewport.height * aspectRatio)
        let height = min(viewport.height, viewport.width / aspectRatio)
        return CGRect(x: (viewport.width - width) / 2, y: (viewport.height - height) / 2, width: width, height: height)
    }

    public func mouse(
        _ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect, blocksForwarding: Bool = false
    ) {
        _ = receiveMouse(event, at: position, in: picture, visibleRect: nil, blocksForwarding: blocksForwarding)
    }

    func mouseRejection(
        _ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect, visibleRect: CGRect?,
        blocksForwarding: Bool
    ) -> MouseInputDropReason? {
        if isFileDragTargeted { return .fileDrag }
        guard !isShuttingDown, !inputSuspendedForReconnect, inputChannelState != .closed else { return .inputUnavailable }
        guard position.x.isFinite, position.y.isFinite,
              picture.width.isFinite, picture.height.isFinite, picture.width > 0, picture.height > 0,
              picture.minX.isFinite, picture.minY.isFinite else { return .outsidePicture }
        // A release must follow a forwarded press even if the pointer left the picture.
        if case .up(let button, _) = event, localButtons.contains(button) { return nil }
        if blocksForwarding { return .localControl }
        guard picture.contains(position), visibleRect?.contains(position) != false else { return .outsidePicture }

        switch event {
        case .down(let button, let count):
            if count <= 0 { return .invalidClickCount }
            return localButtons.contains(button) ? .duplicateDown : nil
        case .up:
            return .unmatchedUp
        default:
            return nil
        }
    }

    func receiveMouse(
        _ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect, visibleRect: CGRect?,
        blocksForwarding: Bool
    ) -> MouseInputDropReason? {
        if let reason = mouseRejection(event, at: position, in: picture, visibleRect: visibleRect,
                                       blocksForwarding: blocksForwarding) {
            return reason
        }
        let point = CGPoint(x: min(1, max(0, (position.x - picture.minX) / picture.width)),
                            y: min(1, max(0, (position.y - picture.minY) / picture.height)))
        switch event {
        case .move:
            pendingMove = (point, localButtons.isEmpty ? capturedModifierFlags() : nil)
        case .drag:
            pendingMove = (point, nil)
        case .down(let button, let count):
            localButtons.insert(button)
            if pendingMove?.hoverFlags != nil, openPointerPeer != nil { pendingMove = nil }
            enqueueOrderedInput(.down(button, count, point))
        case .up(let button, let count):
            localButtons.remove(button)
            enqueueOrderedInput(.up(button, max(1, count), point))
        case .scroll(let scroll):
            if scroll.deltaX.isFinite, scroll.deltaY.isFinite {
                enqueueOrderedInput(.scroll(sessionSettings.adjusted(scroll), at: point))
            }
        }
        return nil
    }

    private func capturedModifierFlags() -> CGEventFlags {
        capturedKeys.reduce(into: CGEventFlags()) { flags, captured in
            if captured.value == .forwarded, let modifier = KeyboardModifier.matching(captured.key) {
                flags.formUnion(modifier.flags)
            }
        }
    }

    public func releaseInput() {
        guard !isShuttingDown, !inputSuspendedForReconnect, inputChannelState != .closed else { return }
        cancelPendingInput()
        flushOrderedInput()
    }

    private func cancelPendingInput() {
        clearInputQueue(enqueueRelease: true)
        // Match local key-ups with their captured key-downs after capture is toggled off.
        capturedKeys = capturedKeys.mapValues { _ in .suppressUntilKeyUp }
    }

    private func enqueueOrderedInput(_ action: InputMessage.Action) {
        enqueueOrderedInput(CollectionOfOne(action))
    }

    private func enqueueOrderedInput(_ actions: some Sequence<InputMessage.Action>) {
        if let pendingMove, pendingMove.hoverFlags == nil || openPointerPeer == nil {
            orderedInput.append(.move(pendingMove.point))
            self.pendingMove = nil
        }
        orderedInput.append(contentsOf: actions)
        flushOrderedInput()
    }

    private func flushOrderedInput() {
        guard reconnection == nil, inputChannelState == .open else { return }
        if reconnectInputResetPending {
            guard iceDisconnection == nil, pictureReady else { return }
            if orderedInput.isEmpty { orderedInput = [.releaseAll] }
        }
        while let action = orderedInput.first {
            // Display frames and newly queued input must respect the release backoff.
            if action == .releaseAll, inputRetry != nil { return }
            let sent = sendInput(action)
            guard inputChannelState == .open else { return }
            if sent {
                inputSendBlockedAt = nil
                orderedInput.removeFirst()
                if action == .releaseAll {
                    reconnectInputResetPending = false
                    startKeyboardTap()
                }
                continue
            }
            if action == .releaseAll {
                scheduleInputRetry(after: releaseRetryDelay)
                releaseRetryDelay = min(releaseRetryDelay * 2, .milliseconds(250))
                return
            }

            let now = ContinuousClock.now
            let blockedAt = inputSendBlockedAt ?? now
            inputSendBlockedAt = blockedAt
            if blockedAt.duration(to: now) >= .milliseconds(250) {
                captureSuspended = true
                let pendingHover = pendingMove?.hoverFlags != nil && openPointerPeer != nil ? pendingMove : nil
                cancelPendingInput()
                pendingMove = pendingHover
                continue
            }
            scheduleInputRetry(after: .milliseconds(50))
            return
        }
        orderedInput = []
        inputRetry?.cancel()
        inputRetry = nil
    }

    private func scheduleInputRetry(after delay: Duration) {
        guard inputRetry == nil else { return }
        inputRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            inputRetry = nil
            flushOrderedInput()
        }
    }

    public func displayFrame() {
        if inputSuspendedForReconnect {
            flushOrderedInput()
            return
        }
        if let pendingMove, let flags = pendingMove.hoverFlags, let peer = openPointerPeer {
            if peer.sendPointer(InputMessage(nextHoverID, hoverAt: pendingMove.point, modifierFlags: flags)) {
                nextHoverID += 1
                self.pendingMove = nil
            }
            flushOrderedInput()
            return
        }
        flushOrderedInput()
        guard inputChannelState == .open, orderedInput.isEmpty, let pendingMove,
              session?.peer.hasInputBufferCapacity == true else { return }
        if sendInput(.move(pendingMove.point)) { self.pendingMove = nil }
    }

    public func sampleStatistics() async -> ControllerSessionStatistics? {
        guard let session, let peer = session.peer as? any ControllerSessionPeer else { return nil }
        let report = await peer.readStatistics()
        guard !Task.isCancelled, self.session === session else { return nil }
        let hostVideo = hostVideoSample.flatMap {
            now() - $0.receivedAt < videoDiagnosticsInterval * 2 ? $0.sample : nil
        }
        let statistics = ControllerSessionStatistics(
            report: report, previousVideo: previousVideoStatistics,
            hostVideo: hostVideo, renderIntervalSeconds: renderIntervalSeconds()
        )
        previousVideoStatistics = report.inboundVideo
        sessionStatistics = statistics
        return statistics
    }

    private func startStatisticsSampling(for current: SignalingSession) {
        statisticsTask = Task { [weak self, weak current] in
            let clock = ContinuousClock()
            let start = clock.now
            var nextSample = start + .seconds(1)
            var nextLog = start + videoDiagnosticsInterval
            while !Task.isCancelled {
                do { try await clock.sleep(until: nextSample) }
                catch { return }
                guard let self, let current, session === current else { return }
                let statistics = await sampleStatistics()
                let sampledAt = clock.now
                if sampledAt >= nextLog, let statistics {
                    logVideoDiagnostics(statistics.diagnosticLines(inputEchoRTT: inputEchoRTT).joined(separator: " | "))
                    nextLog = max(nextLog + videoDiagnosticsInterval, sampledAt + .seconds(1))
                }
                nextSample = max(nextSample + .seconds(1), sampledAt)
            }
        }
    }

    /// Reports the overlay's latest connection fields to the Go service every 10 seconds while the session runs, for
    /// the admin console (DKS-512). It goes over whichever signaling connection is registered then, so it continues
    /// after signaling reconnects; a session that ends stops it, and its replacement starts its own.
    private func startStatsReporting(for current: SignalingSession) {
        let first = now() + sessionStatsInterval
        statsReportTask = Task { [weak self, weak current, sleepUntil] in
            var next = first
            while !Task.isCancelled {
                do { try await sleepUntil(next) }
                catch { return }
                guard let self, let current, session === current else { return }
                if let statistics = sessionStatistics, signalingReady, let socket {
                    let report = statistics.sessionStats(sessionID: current.id, inputEchoRTT: inputEchoRTT)
                    try? await socket.send(SignalingMessage(.sessionStats(report)))
                }
                next = max(next + sessionStatsInterval, now() + .seconds(1))
            }
        }
    }

    private func sendInput(_ action: InputMessage.Action) -> Bool {
        guard let peer = session?.peer else { return false }
        let id = nextInputID
        let message = InputMessage(id, action)
        inputEchoes.beginSend(message, at: now())
        let sent = peer.sendInput(message)
        inputEchoes.finishSend(accepted: sent, at: now())
        logInputDebug("sendInput type=\(message.typeName) eventID=\(id) accepted=\(sent)",
                      logger: inputLogger, rollingLog: diagnosticDebugLog)
        guard sent else { return false }
        nextInputID += 1
        return true
    }

    private func clearInput() {
        inputChannelState = .closed
        sentVideoRequest = nil
        videoRequestRetry?.cancel()
        videoRequestRetry = nil
        shutdownRelease?.completion.finish()
        shutdownSessionEnd?.finish()
        inputEchoes = InputEchoTracker()
        captureSuspended = false
        stopKeyboardTap()
        keyboardTapState = .stopped
        clearInputQueue()
    }

    private func clearInputQueue(enqueueRelease: Bool = false) {
        // A pending release already covers the inputs this cancellation discards.
        if !enqueueRelease || orderedInput.first != .releaseAll {
            inputRetry?.cancel()
            inputRetry = nil
            inputSendBlockedAt = nil
            releaseRetryDelay = .milliseconds(50)
        }
        pendingMove = nil
        orderedInput = enqueueRelease ? [.releaseAll] : []
        localButtons.removeAll()
    }

    public init(
        name: String, installationID: String, makePeer: @escaping MakeControllerPeer,
        access: any ControllerPermissionAccess = SystemControllerPermissionAccess(),
        makeConnection: @escaping (String) -> (any SignalingConnection)? = {
            SignalingSocket(serverAddress: $0, logSubsystem: "com.dkeepersun.macdesktop.controller")
        },
        account: AccountSignIn? = nil,
        keyboard: any KeyboardEventTap = QuartzKeyboardEventTap(),
        keyboardCapturePreferred: Bool = true,
        saveKeyboardCapturePreference: @escaping (Bool) -> Void = { _ in },
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        },
        savedHostID: String? = nil,
        resumeHostID: String? = nil,
        renderIntervalSeconds: @escaping @MainActor () -> Double? = { nil },
        logVideoDiagnostics: (@MainActor (String) -> Void)? = nil,
        logSessionReconnect: (@MainActor (String) -> Void)? = nil,
        diagnosticDebugLog: RollingDebugLog? = nil,
        clipboard: (any Clipboard)? = nil,
        fileTransfers: FileTransferConfiguration? = nil,
        transferSleep: @escaping TransferSleep = { try await Task.sleep(for: $0) },
        clipboardSyncEnabled: Bool = true,
        saveClipboardSyncPreference: @escaping (Bool) -> Void = { _ in },
        hostHistoryDefaults: UserDefaults? = nil, wallClock: @escaping () -> Date = { .now },
        sharedHostCodes: (any ShareCodeStorage<SharedHostCodes>)? = nil,
        sessionSettings: ControllerSessionSettings = ControllerSessionSettings(),
        displaySleep: any DisplaySleepPrevention = SystemDisplaySleepPrevention(),
        videoPriority: SessionVideoPriority = .quality,
        saveVideoPriority: @escaping (SessionVideoPriority) -> Void = { _ in }
    ) {
        self.sessionSettings = sessionSettings
        self.displaySleep = displaySleep
        self.videoPriority = videoPriority
        self.saveVideoPriority = saveVideoPriority
        self.access = access
        accessibilityGranted = access.accessibilityGranted
        self.name = name
        self.installationID = installationID
        self.makePeer = makePeer
        self.makeConnection = makeConnection
        self.account = account
        self.sharedHostCodes = sharedHostCodes
        self.hostHistoryDefaults = hostHistoryDefaults
        self.wallClock = wallClock
        hostHistory = hostHistoryDefaults?.data(forKey: Self.hostHistoryKey).flatMap {
            try? JSONDecoder().decode([String: ControllerHostActivity].self, from: $0)
        } ?? [:]
        self.keyboard = keyboard
        self.keyboardCapturePreferred = keyboardCapturePreferred
        self.saveKeyboardCapturePreference = saveKeyboardCapturePreference
        self.now = now
        self.sleepUntil = sleepUntil
        self.renderIntervalSeconds = renderIntervalSeconds
        self.diagnosticDebugLog = diagnosticDebugLog
        let videoLogger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "video")
        self.logVideoDiagnostics = logVideoDiagnostics ?? { message in
            videoLogger.notice("\(message, privacy: .public)")
        }
        let signalingLogger = logger
        self.logSessionReconnect = logSessionReconnect ?? { message in
            signalingLogger.notice("\(message, privacy: .public)")
        }
        lastConnectedHostID = savedHostID
        self.resumeHostID = resumeHostID ?? savedHostID
        transferPresentation = TransferPresentation(sleep: transferSleep)
        self.clipboard = clipboard
        self.fileTransfers = fileTransfers
        self.transferSleep = transferSleep
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.saveClipboardSyncPreference = saveClipboardSyncPreference
        fileTransfers?.scheduleStagingCleanup()
        followAccount()
        permissionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                self?.refreshAccessibility()
            }
        }
    }

    deinit {
        permissionMonitor?.cancel()
        iceDisconnection?.cancel()
        reconnectTimer?.cancel()
        reconnectSend?.cancel()
        videoRequestRetry?.cancel()
        hiddenPictureTimer?.cancel()
    }

    /// Reconnects once a sign-in stores a new credential. Signing out or a rejected credential leaves
    /// the controller offline instead.
    private func followAccount() {
        guard let account else { return }
        withObservationTracking {
            _ = account.state
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if let credential = self.account?.credential?.credential, credential != self.registeredCredential,
                   let address = self.address {
                    self.connect(to: address)
                }
                self.followAccount()
            }
        }
    }

    public func testConnection(to address: String, name: String) async throws {
        try Task.checkCancellation()
        guard let connection = makeConnection(address) else { throw ServerConnectionFailure.invalidAddress }

        // A credential only works on its own Go service.
        let credential = account?.credential.flatMap { $0.belongs(to: address) ? $0.credential : nil }
        let registration = SignalingMessage(.registerControllerTest(name: name, installationID: installationID),
                                            deviceCredential: credential)
        let outcomes = AsyncStream<Result<Void, ServerConnectionFailure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = now() + Self.registrationLimit
        let timeout = Task { [sleepUntil] in
            try await sleepUntil(deadline)
            outcomes.continuation.yield(.failure(.network(.timeout)))
        }
        let probe = Task {
            do {
                try await connection.run(registering: {
                    try await connection.send(registration)
                }, receiving: { message in
                    if message.kind == .deviceList { outcomes.continuation.yield(.success(())) }
                })
                outcomes.continuation.yield(.failure(.network(.interrupted)))
            } catch {
                let failure = ServerConnectionFailure(error)
                logger.error("Connection test failed: \(String(describing: error), privacy: .public)")
                outcomes.continuation.yield(.failure(failure))
            }
        }
        defer {
            outcomes.continuation.finish()
            timeout.cancel()
            probe.cancel()
            connection.abort()
        }
        var results = outcomes.stream.makeAsyncIterator()
        guard let result = await results.next() else { throw CancellationError() }
        try Task.checkCancellation()
        try result.get()
    }

    public func connect(to address: String, retryRejectedRegistration: Bool = false) {
        guard !isShuttingDown else { return }
        let retrying = switch serverStatus {
        case .failed(.invalidAddress), .failed(.replaced): reconnectStartedAt == nil
        // Saving the settings tries again.
        case .failed(.accountRequired), .failed(.credentialRejected), .failed(.signedOut):
            retryRejectedRegistration
        default: false
        }
        let addressChanged = self.address != address
        // A credential from another Go service does not count there.
        if addressChanged { account?.serverAddressChanged(to: address) }
        let credential = account?.credential?.credential
        guard retrying || addressChanged || credential != registeredCredential else { return }
        registeredCredential = credential
        if addressChanged, self.address != nil {
            resumeHostID = nil
            lastConnectedHostID = nil
            pendingSessionEnd = nil
        }
        if addressChanged {
            // Another Go service: register there before the main window, even with the same credential.
            mainWindowCredential = nil
            startupFailure = nil
        }
        self.address = address
        restartConnection(to: address)
    }

    /// 「重试」 in the sign-in window: registers again right away instead of waiting for the next automatic attempt,
    /// including after refusals the controller does not retry by itself (an outdated App or Go service).
    public func retryConnection() {
        guard !isShuttingDown, case .failed = startupPhase, let address else { return }
        startupFailure = nil
        registeredCredential = account?.credential?.credential
        restartConnection(to: address)
    }

    private func restartConnection(to address: String) {
        // Another sign-in or another Go service has hosts of its own.
        lastHostList = []
        lastReplacementAt = nil
        serverStatus = .reconnecting
        stopReconnecting()
        if state.active { state = .disconnected(.controllerDisconnected) }
        clearSession()
        discardConnection()
        startConnection(address: address)
    }

    private func discardConnection() {
        let previous = connectionTask
        let previousSocket = socket
        connectionTask = nil
        clearSignaling()
        previous?.cancel()
        guard let previous, let previousSocket else { return }

        // SignalingSocket.finishClose bounds the handshake. This deadline also bounds waiting for the reader to exit.
        let deadline = now() + .seconds(1)
        closingConnection = Task { [sleepUntil] in
            let (closed, completion) = AsyncStream<Void>.makeStream()
            let finished = Task {
                await previousSocket.close(with: .goingAway)
                await previous.value
                completion.finish()
            }
            let timeout = Task {
                do { try await sleepUntil(deadline) }
                catch { return }
                guard !Task.isCancelled else { return }
                previousSocket.abort()
                completion.finish()
            }
            var closeEvents = closed.makeAsyncIterator()
            _ = await closeEvents.next()
            timeout.cancel()
            finished.cancel()
        }
    }

    private func clearSignaling(keepingHosts: Bool = false) {
        if case .connected = serverStatus { serverStatus = .reconnecting }
        if signalingReady { recordOnlineHosts(in: hosts) }
        socket = nil
        signalingReady = false
        removingSharedHostIDs.removeAll()
        if !keepingHosts {
            hosts = []
            hostThumbnails = [:]
        }
        cancelReconnectRequest()
    }

    private func startConnection(
        address: String, retryAt: ContinuousClock.Instant? = nil
    ) {
        connectionTask = Task { [weak self, sleepUntil, closingConnection] in
            await closingConnection?.value
            if let retryAt {
                do { try await sleepUntil(retryAt) }
                catch { return }
            }
            guard let self, !Task.isCancelled, !isShuttingDown else { return }
            if reconnection != nil, activeReconnectDeadline == nil { return }
            let credential = registeredCredential
            serverStatus = .reconnecting
            guard let connection = makeConnection(address) else {
                serverStatus = .failed(.invalidAddress)
                return
            }
            socket = connection
            var registrationTimedOut = false
            let deadline = now() + Self.registrationLimit
            let registrationTimeout = Task { [weak self, sleepUntil] in
                try await sleepUntil(deadline)
                guard let self, !Task.isCancelled, socket === connection, !signalingReady else { return }
                registrationTimedOut = true
                connection.abort()
            }
            var failure = ServerConnectionFailure.network(.interrupted)
            do {
                try await connection.run(registering: {
                    guard self.socket === connection else { throw CancellationError() }
                    try Task.checkCancellation()
                    let resume: SessionResume
                    if self.inputChannelState == .open, let session = self.session, let hostID = self.selectedHostID {
                        let elapsed = self.sessionEstablishedAt?.duration(to: self.now()).components.seconds ?? 0
                        resume = SessionResume(sessionID: session.id, peerInstallationID: hostID, elapsedSeconds: elapsed)
                    } else {
                        resume = self.pendingSessionEnd ?? SessionResume()
                    }
                    try await connection.send(ControllerSignaling.registration(
                        name: self.name, installationID: self.installationID, deviceCredential: credential,
                        sessionResume: resume
                    ))
                }, receiving: { message in
                    if message.kind == .deviceList { registrationTimeout.cancel() }
                    try await self.receive(message, from: connection)
                })
            } catch {
                failure = ServerConnectionFailure(error)
                if !Task.isCancelled {
                    // The user sees the kind in Chinese (DKS-541); the system's own wording is for the diagnostics.
                    logger.error("控制端信令失败：\(failure.localizedDescription, privacy: .public)（\(String(describing: error), privacy: .public)）")
                }
            }
            registrationTimeout.cancel()

            guard !Task.isCancelled, socket === connection else { return }
            if registrationTimedOut { failure = .network(.timeout) }
            // A 4007 without a credential leaves the keychain alone: a failed keychain read must not delete a valid one.
            if failure == .credentialRejected, let credential {
                // Retrying with the same credential would be refused forever: sign in again instead.
                // Forget only that credential; a sign-in may have replaced it meanwhile.
                if account?.credential?.credential == credential { account?.credentialRejected() }
                if registeredCredential == credential { registeredCredential = nil }
                if mainWindowCredential == credential { mainWindowCredential = nil }
            }
            if failure == .replaced {
                handleSignalingReplacement(address: address)
                return
            }
            let wasReady = signalingReady
            let shouldRetry = failure.retriesAutomatically
            // This installation may no longer register: nothing of its sessions is resumed, and its hosts go.
            let signedOut = failure == .deviceRemoved || failure == .credentialRejected || failure == .accountRequired
            if signedOut { lastHostList = [] }
            let shouldRecoverSession = shouldRetry && failure != .deviceRemoved
            serverStatus = wasReady && shouldRetry ? .reconnecting : .failed(failure)
            let retryAt = now() + .seconds(wasReady ? 1 : 8)
            if shouldRecoverSession, inputChannelState == .open {
                if wasReady {
                    logger.notice("Signaling reconnect reason=signalingLost with input channel open")
                }
                clearSignaling(keepingHosts: true)
                startConnection(address: address, retryAt: retryAt)
                return
            }
            if shouldRecoverSession, beginReconnect(.signalingLost) {
                discardConnection()
                return
            }
            clearSignaling()
            if signedOut {
                pendingSessionEnd = nil
                resumeHostID = nil
                lastConnectedHostID = nil
            }
            if reconnectStartedAt != nil { lastConnectedHostID = nil }
            stopReconnecting()
            if state.active {
                let reason: DisconnectReason = switch failure {
                case _ where signedOut: .controllerDisconnected
                // The network between this Mac and the Go service failed (DKS-273). Refusals, certificates
                // and addresses show in the Go service status instead.
                case let .network(kind) where kind.isThisMacsNetwork: .serverUnreachable
                default: .networkInterrupted
                }
                state = .disconnected(reason)
            }
            clearSession()
            if shouldRetry {
                startConnection(address: address, retryAt: retryAt)
            }
        }
    }

    private func handleSignalingReplacement(address: String) {
        connectionTask = nil
        if reconnection != nil, beginReconnect(.signalingReplaced) {
            // The existing session reconnect timer starts the next attempt.
            serverStatus = .reconnecting
            clearSignaling(keepingHosts: true)
            return
        }

        let replacedAt = now()
        let shouldRetry = lastReplacementAt.map { replacedAt >= $0 + Self.replacementRetryWindow } ?? true
        lastReplacementAt = replacedAt
        serverStatus = shouldRetry ? .reconnecting : .failed(.replaced)
        clearSignaling(keepingHosts: shouldRetry)
        resumeHostID = nil
        lastConnectedHostID = nil
        stopReconnecting()
        if state.active { state = .disconnected(.networkInterrupted) }
        clearSession()
        if shouldRetry { startConnection(address: address) }
    }

    @discardableResult
    private func beginReconnect(_ reason: ReconnectReason, endSessionOnService: Bool = false) -> Bool {
        guard !isShuttingDown, sessionSettings.reconnectsAutomatically, let selectedHostID,
              let establishedAt = sessionEstablishedAt ?? reconnection?.sessionEstablishedAt else { return false }
        let triggeredAt = now()
        let alreadyReconnecting = reconnection != nil
        let startedAt = reconnectStartedAt ?? triggeredAt
        let elapsed = establishedAt.duration(to: triggeredAt)
        logSessionReconnect("Session reconnect reason=\(reason.rawValue) elapsed=\(elapsed)")
        if !alreadyReconnecting {
            reconnection = Reconnection(
                startedAt: startedAt, sessionEstablishedAt: establishedAt, sessionIDs: priorSessionIDsUntilInput
            )
        }
        if let id = session?.id {
            reconnection?.sessionIDs.insert(id)
            if endSessionOnService { reconnection?.sessionIDToEnd = id }
        }
        clearPeer()
        guard !alreadyReconnecting else { return true }
        state = .reconnecting
        let limit = startedAt + Self.reconnectLimit
        reconnectTimer = Task { [weak self, sleepUntil] in
            var delay = Duration.seconds(1)
            var next = startedAt + delay
            while !Task.isCancelled {
                do { try await sleepUntil(min(next, limit)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                let time = now()
                if time >= limit {
                    _ = endReconnect(expiredReconnectReason)
                    return
                }
                delay = min(delay * 2, .seconds(8))
                next = time + delay
                reconnection?.attemptDeadline = min(next, limit)
                attemptReconnect(to: selectedHostID)
            }
        }
        return true
    }

    /// What the user can check when the 60-second reconnect budget runs out (DKS-273).
    private var expiredReconnectReason: DisconnectReason {
        if !signalingReady { return .serverUnreachable }
        if reconnection?.hostOffline == true || selectedHostID.map({ onlineHost(withID: $0) == nil }) == true {
            return .hostOffline
        }
        return .reconnectTimedOut
    }

    private func attemptReconnect(to hostID: String) {
        if let id = session?.id {
            reconnection?.sessionIDToEnd = id
            clearPeer()
        }

        if reconnectSend != nil || reconnection?.awaitingSessionReply == true || (connectionTask != nil && !signalingReady) {
            // A request may have reached the Go service without its reply reaching us.
            // Re-registering the installation retires any unknown session on the old socket.
            discardConnection()
        }
        if let socket, signalingReady {
            sendReconnectRequest(to: hostID, on: socket)
        } else if let address {
            startConnection(address: address)
        }
    }

    private func sendReconnectRequest(to hostID: String, on connection: any SignalingConnection) {
        guard let reconnection, let deadline = activeReconnectDeadline,
              reconnectSend == nil, !reconnection.awaitingSessionReply, session == nil else { return }
        reconnectSend = Task { [weak self] in
            guard let self, !Task.isCancelled, socket === connection else { return }
            do {
                if let id = self.reconnection?.sessionIDToEnd {
                    try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
                    guard !Task.isCancelled, socket === connection else { return }
                    self.reconnection?.sessionIDToEnd = nil
                }
                guard activeReconnectDeadline == deadline else {
                    reconnectSend = nil
                    return
                }
                self.reconnection?.awaitingSessionReply = true
                try await connection.send(SignalingMessage(.sessionRequest(hostInstallationID: hostID, reconnecting: true)))
                guard !Task.isCancelled, socket === connection else { return }
                reconnectSend = nil
            } catch {
                guard !Task.isCancelled, socket === connection else { return }
                if !state.active, selectedHostBeingRemoved == hostID {
                    reconnectSend = nil
                    try? await finishCancelledSessionRequest(on: connection)
                } else {
                    discardConnection()
                }
            }
        }
    }

    private func stopReconnecting(keepingRequest: Bool = false) {
        reconnectTimer?.cancel()
        reconnectTimer = nil
        if !keepingRequest { cancelReconnectRequest() }
        reconnection = nil
    }

    private func cancelReconnectRequest() {
        reconnectSend?.cancel()
        reconnectSend = nil
        reconnection?.awaitingSessionReply = false
    }

    private func endReconnect(_ reason: DisconnectReason) -> Task<Void, Never>? {
        let pendingRequest = reconnection?.awaitingSessionReply == true
        let id = session?.id ?? reconnection?.sessionIDToEnd
        finishReconnect(reason)
        // Keep the host list usable after the session budget ends. Registration here is
        // independent of session requests, including when an unknown reply requires a new socket, or when
        // the host ended the session over the peer while signaling was down (DKS-483).
        if pendingRequest || socket == nil {
            discardConnection()
            if let address { startConnection(address: address) }
        }
        let endReason: DisconnectReason = reason.isInterruption ? .networkInterrupted : .peerEnded
        return id.flatMap { notifyEnd(id: $0, reason: endReason) }
    }

    private func finishReconnect(_ reason: DisconnectReason) {
        lastConnectedHostID = nil
        sessionRestore = nil
        stopReconnecting()
        finishSession(reason)
    }

    public func requestSession(with host: Device) async throws -> Bool {
        guard reconnectStartedAt == nil else { return false }
        return try await requestSession(with: host, restoring: false)
    }

    private func onlineHost(withID installationID: String) -> Device? {
        hosts.first { $0.installationID == installationID && $0.online }
    }

    private func requestSession(with host: Device, restoring: Bool) async throws -> Bool {
        guard signalingReady, let socket, host.role == .host, host.online,
              !isRemovingSharedHost(host.installationID),
              onlineHost(withID: host.installationID) != nil else { return false }
        if let selectedHostID {
            guard state.active, selectedHostID == host.installationID else { return false }
            if !restoring { sessionRestore = nil }
            return true
        }
        state = .connecting
        selectedHostID = host.installationID
        requestedHost = host
        sessionRestore = restoring ? .requested : nil
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket, selectedHostID == host.installationID {
                logger.error("控制端会话请求失败：\(error.localizedDescription)")
                if !state.active, selectedHostBeingRemoved == host.installationID {
                    try? await finishCancelledSessionRequest(on: socket)
                } else {
                    state = .disconnected(.serverUnreachable)
                    selectedHostID = nil
                    sessionRestore = nil
                }
            }
            throw error
        }
    }

    private func finishCancelledSessionRequest(
        on connection: any SignalingConnection, ending sessionID: String? = nil
    ) async throws {
        let hostToRemove = selectedHostBeingRemoved
        cancelReconnectRequest()
        clearSession()
        if let sessionID {
            if hostToRemove != nil {
                await notifyEnd(id: sessionID, reason: .peerEnded)?.value
            } else {
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: sessionID, reason: .peerEnded)))
            }
        }
        if let hostToRemove { await sendSharedHostRemoval(hostToRemove, on: connection) }
    }

    private func receive(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        guard !Task.isCancelled, socket === connection else { return }
        switch message.payload {
        case let .deviceList(devices):
            let firstList = !signalingReady
            signalingReady = true
            if firstList, let address {
                if let registeredCredential {
                    mainWindowCredential = registeredCredential
                    startupFailure = nil
                }
                serverStatus = .connected(ServerAddress.webSocketURL(for: address)?.host() ?? address)
                // Grants last only while connected: ask again for the hosts this sign-in added (DKS-508).
                sendStoredShareCodes(on: connection)
            }
            updateHosts(from: devices, firstList: firstList)
            if firstList, let selectedHostID, reconnectStartedAt != nil {
                sendReconnectRequest(to: selectedHostID, on: connection)
            }
            if case let .interrupted(hostID) = sessionRestore, onlineHost(withID: hostID) == nil {
                sessionRestore = nil
                state = .idle
            }
            if let resumeHostID {
                self.resumeHostID = nil
                if !state.active, let host = onlineHost(withID: resumeHostID) {
                    _ = try? await requestSession(with: host, restoring: true)
                }
            }
        case let .hostThumbnails(notices):
            for notice in notices where onlineHost(withID: notice.hostInstallationID) != nil {
                switch notice.update {
                case let .image(thumbnail): hostThumbnails[notice.hostInstallationID] = thumbnail
                case .cleared: hostThumbnails[notice.hostInstallationID] = nil
                }
            }
        case let .shareCodeAccepted(code, hostInstallationID):
            pendingShareCodes.remove(code)
            updateSharedHostCodes { codes in
                codes.entries.removeAll { $0.code == code || $0.hostInstallationID == hostInstallationID }
                codes.entries.append(SharedHostCodes.Entry(code: code, hostInstallationID: hostInstallationID))
            }
        case let .shareCodeRejected(code, reason, temporary):
            pendingShareCodes.remove(code)
            // A temporary refusal is no reason to forget a code that may still work (DKS-520).
            if !temporary { updateSharedHostCodes { $0.entries.removeAll { $0.code == code } } }
            shareCodeNotice = reason
        case let .shareCodeRevoked(hostInstallationID, reason):
            updateSharedHostCodes { $0.entries.removeAll { $0.hostInstallationID == hostInstallationID } }
            let name = hosts.first { $0.installationID == hostInstallationID }?.name
            shareCodeNotice = name.map { "「\($0)」已不再分享给你：\(reason)" } ?? reason
        case let .sessionStarted(id, iceServers, _, _, _, confirmInputChannel) where selectedHostID != nil && session == nil:
            guard state.active else {
                try await finishCancelledSessionRequest(on: connection, ending: id)
                return
            }
            if let attempt = reconnection {
                guard attempt.awaitingSessionReply else { return }
                reconnection?.awaitingSessionReply = false
                reconnection?.hostOffline = false
                reconnection?.sessionIDs.insert(id)
                guard activeReconnectDeadline != nil else {
                    reconnection?.sessionIDToEnd = id
                    return
                }
            }
            do {
                let peer = try makePeer(iceServers, .h264)
                let current = SignalingSession(id: id, peer: peer)
                session = current
                pendingSessionEnd = nil
                current.installClipboardTransfer(clipboard: clipboard, role: .controller,
                                                 enabled: clipboardSyncEnabled, sleep: transferSleep, files: fileTransfers) {
                    [weak self, weak current] event in
                    guard let self, let current, session === current else { return }
                    if case let .statusChanged(status) = event {
                        clipboardSyncStatus = status
                        if status == .unavailable { cancelFileDrag() }
                    }
                    transferPresentation.receive(event)
                }
                inputChannelState = .connecting
                peer.onInput = { [weak self, weak current] event in
                    guard let self, let current, self.session === current else { return }
                    switch event {
                    case .opened where inputChannelState == .connecting:
                        inputChannelState = .open
                        priorSessionIDsUntilInput.removeAll()
                        // The replacement's input can open before its first frame. From now on a late end of an
                        // earlier session no longer ends this one (DKS-483).
                        reconnection?.sessionIDs = [id]
                        if reconnection == nil { markSessionEstablished() }
                        inputLogger.notice("Input channel opened")
                        sendVideoRequest()
                        if confirmInputChannel {
                            Task { [weak self, weak current] in
                                guard let self, let current, session === current, socket === connection,
                                      inputChannelState == .open else { return }
                                try? await connection.send(SignalingMessage(.inputChannelReady(sessionID: id)))
                            }
                        }
                        flushOrderedInput()
                        startKeyboardTap()
                    case .closed:
                        inputLogger.notice("WebRTC reported input channel closed")
                        hostVideoSample = nil
                        hostCaptureInterruption = nil
                        hostDisplayChange = nil
                        inputEchoRTTAtChannelClose = inputEchoRTT ?? inputEchoRTTAtChannelClose
                        clearInput()
                    case .sessionEnded(let notice) where inputChannelState == .open && !isShuttingDown:
                        // The host ended the session on purpose. This arrives over the peer even while the Go
                        // service is unreachable, so nothing reconnects (DKS-483). Report the end too, now or
                        // once signaling recovers: a host that quits may never get to report it.
                        // Someone on the Mac mini ended it, unless the host itself went away (DKS-541) or installs an
                        // update (DKS-595).
                        let reason: DisconnectReason = switch notice {
                        case .hostDisconnected?: .hostDisconnected
                        case .hostUpdating?: .hostUpdating
                        default: .hostEndedSession
                        }
                        inputLogger.notice("Host ended the session over the input channel reason=\(reason.rawValue, privacy: .public)")
                        rememberSessionEnd(id)
                        if reconnectStartedAt != nil {
                            _ = endReconnect(reason)
                        } else {
                            finishSession(reason)
                            _ = notifyEnd(id: id, reason: .peerEnded)
                        }
                    case .hostVideoDiagnostics(let sample) where inputChannelState == .open:
                        hostVideoSample = (sample, now())
                    case .hostCaptureStatus(let status) where inputChannelState == .open:
                        inputLogger.notice("Host capture interruption=\(status.interruption?.rawValue ?? "none", privacy: .public) displayChange=\(status.displayChange?.rawValue ?? "none", privacy: .public)")
                        hostCaptureInterruption = status.interruption
                        hostDisplayChange = status.displayChange
                    case .message(let message) where inputChannelState == .open:
                        switch message.action {
                        case .echo:
                            logInputDebug("Received inputEcho eventID=\(message.eventID)",
                                          logger: inputLogger, rollingLog: diagnosticDebugLog)
                            inputEchoes.receive(message.eventID, at: now(), deliveredAt: message.receivedAt)
                            if let shutdownRelease, shutdownRelease.eventID == message.eventID {
                                shutdownRelease.completion.finish()
                            }
                        case .notExecuted:
                            logInputDebug("Received inputNotExecuted eventID=\(message.eventID)",
                                          logger: inputLogger, rollingLog: diagnosticDebugLog)
                            inputEchoes.discardUnexecuted(message.eventID)
                        default:
                            break
                        }
                    default:
                        break
                    }
                }
                peer.onICEConnectivityChange = { [weak self, weak current] event in
                    guard let self, let current, session === current else { return }
                    iceConnectivityChanged(event, for: current)
                }
                peer.onCursor = { [weak self, weak current] shape in
                    guard let self, let current, self.session === current else { return }
                    if let cursor = cursorImages.cursor(for: shape) { currentCursor = cursor }
                }
                current.observePath { [weak self, weak current] path in
                    guard let self, !isShuttingDown, let current, self.session === current else { return }
                    switch path {
                    case .direct: setPeerState(.direct)
                    case .relay: setPeerState(.relay)
                    case .connecting: setPeerState(.connecting)
                    case .failed: await peerFailed(.peerFailed)
                    case .iceFailed: await peerFailed(.iceFailed, iceServers: iceServers)
                    case .networkPathChanged: await peerFailed(.networkPathChanged)
                    }
                }
                startStatisticsSampling(for: current)
                startStatsReporting(for: current)
                if sessionRestore == .requested { sessionRestore = .ready }
            } catch {
                if reconnectStartedAt != nil {
                    reconnection?.sessionIDToEnd = id
                } else {
                    finishSession(.networkInterrupted)
                    try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
                }
            }
        case let .sessionRejected(reason) where session == nil && selectedHostID != nil:
            if reconnectStartedAt != nil {
                guard reconnection?.awaitingSessionReply == true else { return }
                reconnection?.awaitingSessionReply = false
                if reason == .hostDisconnected {
                    reconnection?.hostOffline = true
                } else {
                    _ = endReconnect(reason)
                }
            } else if state.active {
                finishSession(reason)
            } else {
                try await finishCancelledSessionRequest(on: connection)
            }
        case let .offer(id, sdp) where session?.id == id:
            session?.receiveDescription(sdp, type: .offer, send: connection.send) { [weak self, weak current = session] in
                guard let self, let current, session === current else { return }
                await peerFailed(.negotiationFailed)
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            session?.addRemoteCandidate(candidate)
        case let .inputChannelProbe(id):
            let open = session?.id == id && inputChannelState == .open
            try await connection.send(SignalingMessage(.inputChannelReady(sessionID: id, open: open)))
        case let .sessionEnded(id, reason) where priorSessionIDsUntilInput.contains(id) && session?.id != id:
            // A restored picture can precede input. Still honor a definitive end of the old session.
            if !reason.isInterruption {
                _ = endReconnect(reason)
            }
        case let .sessionEnded(id, reason) where session?.id == id || reconnection?.sessionIDs.contains(id) == true:
            if id == reconnection?.sessionIDToEnd { reconnection?.sessionIDToEnd = nil }
            if reason.isInterruption {
                let trigger: ReconnectReason = reason == .networkPathChanged ? .networkPathChanged : .remoteSessionInterrupted
                if session?.id == id, !beginReconnect(trigger) { finishSession(reason) }
            } else if reconnectStartedAt != nil {
                if session?.id == id { clearPeer() }
                _ = endReconnect(reason)
            } else {
                finishSession(reason)
            }
        default:
            break
        }
    }

    private func iceConnectivityChanged(_ event: ICEConnectivityChange, for current: SignalingSession) {
        if event == .restored {
            iceDisconnection?.cancel()
            iceDisconnection = nil
            isNetworkUnstable = false
            if reconnectInputResetPending { flushOrderedInput() }
            return
        }
        guard iceDisconnection == nil else { return }
        isNetworkUnstable = true
        let deadline = now() + .seconds(10)
        iceDisconnection = Task { [weak self, weak current, sleepUntil] in
            do { try await sleepUntil(deadline) }
            catch { return }
            guard let self, let current, session === current, !Task.isCancelled else { return }
            iceDisconnection = nil
            isNetworkUnstable = false
            await peerFailed(.iceDisconnectedTimeout)
        }
    }

    private func peerFailed(_ reason: ReconnectReason, iceServers: [ICEServer] = []) async {
        if !beginReconnect(reason, endSessionOnService: true) {
            // Before the session was established, ICE failing means no direct or relayed path worked (DKS-273).
            let neverConnected = reason == .iceFailed && sessionEstablishedAt == nil
            await end(neverConnected ? .iceFailed(iceServers: iceServers) : .networkInterrupted)?.value
        }
    }

    private func setPeerState(_ newState: SessionState) {
        if reconnection != nil {
            reconnection?.path = newState
        } else {
            state = newState
        }
    }

    private func markSessionEstablished() {
        guard sessionEstablishedAt == nil else { return }
        sessionEstablishedAt = now()
        lastConnectedHostID = selectedHostID
        if let selectedHostID {
            hostHistory[selectedHostID, default: ControllerHostActivity()].lastConnected = wallClock()
            saveHostHistory()
        }
    }

    private func saveHostHistory() {
        hostHistoryDefaults?.set(try? JSONEncoder().encode(hostHistory), forKey: Self.hostHistoryKey)
    }

    private func updateHosts(from devices: [Device], firstList: Bool) {
        // An online host is known to remain online until this connection reports a change.
        let previous = firstList ? [] : hosts
        hosts = devices.filter { $0.role == .host }
        removingSharedHostIDs.formIntersection(hosts.lazy.map(\.installationID))
        lastHostList = hosts
        recordOnlineHosts(in: previous + hosts)
        // A new connection sends the thumbnails afresh. A host that went offline, or that this controller no
        // longer sees, sends a new one once it is back.
        let online = Set(hosts.lazy.filter(\.online).map(\.installationID))
        hostThumbnails = firstList ? [:] : hostThumbnails.filter { online.contains($0.key) }
    }

    private func recordOnlineHosts(in hosts: [Device]) {
        let observed = Set(hosts.lazy.filter(\.online).map(\.installationID))
        guard !observed.isEmpty else { return }
        let observedAt = wallClock()
        for id in observed {
            hostHistory[id, default: ControllerHostActivity()].lastSeenOnline = observedAt
        }
        saveHostHistory()
    }

    public func takeRestoredSessionWindowRequest() -> Bool {
        guard hasRestoredSessionWindowRequest else { return false }
        sessionRestore = nil
        return true
    }

    private func finishSession(_ reason: DisconnectReason) {
        let restoringHostID = sessionRestore == nil ? nil : selectedHostID
        let hostWentOffline = restoringHostID.map {
            reason == .hostDisconnected || (reason.isInterruption && onlineHost(withID: $0) == nil)
        } ?? false
        state = hostWentOffline ? .idle : .disconnected(reason)
        clearSession()
        if let restoringHostID, reason.isInterruption, !hostWentOffline {
            // The device list may confirm that the host went offline after either peer reported a failure.
            sessionRestore = .interrupted(hostID: restoringHostID)
        }
    }

    public func disconnect() async {
        await endUserSession()?.value
    }

    /// Adds the host of another account's share code (DKS-508). Only a signed-in, connected controller can: every
    /// device signs in first. The code is kept for this sign-in and sent again after each registration.
    public func addShareCode(_ input: String) {
        guard let credential = account?.credential, signalingReady, let socket else {
            shareCodeNotice = "登录账号并连上 Go 服务后才能添加分享码。"
            return
        }
        guard let code = ShareCode.formatted(input) else {
            shareCodeNotice = "分享码是 12 位字母和数字，例如 7K3M-Q9TD-2XWB。"
            return
        }
        shareCodeNotice = nil
        var codes = storedSharedHostCodes(for: credential)
        if !codes.entries.contains(where: { $0.code == code }) {
            codes.entries.append(SharedHostCodes.Entry(code: code))
            sharedHostCodes?.save(codes)
        }
        send(code, on: socket)
    }

    /// 「移除」 on a shared host's card works only while connected, like 「连接」 (DKS-543): a card kept from a lost
    /// connection would stay until the Go service sends its list again, although its code was gone.
    public func canRemoveSharedHost(_ host: Device) -> Bool {
        host.shared && signalingReady && !isRemovingSharedHost(host.installationID)
    }
    static let removeSharedHostOfflineNotice = "连上 Go 服务后才能移除别人分享的主机。"

    /// Gives up a host another account shared, and forgets its code. The connection may go while the user confirms:
    /// then nothing is removed, and the share code row says why, like adding a code while offline.
    public func removeSharedHost(_ host: Device) {
        guard host.shared else { return }
        guard signalingReady, let socket else {
            shareCodeNotice = Self.removeSharedHostOfflineNotice
            return
        }
        let hostID = host.installationID
        guard hosts.contains(where: { $0.installationID == hostID && $0.shared }),
              removingSharedHostIDs.insert(hostID).inserted else { return }
        let sessionEnd = sessionHostID == hostID ? endUserSession() : nil
        updateSharedHostCodes { $0.entries.removeAll { $0.hostInstallationID == hostID } }
        // A cancelled request still needs its reply before we can report the end.
        guard selectedHostID != hostID else { return }
        Task { [weak self] in
            // Report the end while the Go service still has the share grant.
            await sessionEnd?.value
            await self?.sendSharedHostRemoval(hostID, on: socket)
        }
    }

    private func sendSharedHostRemoval(_ hostID: String, on connection: any SignalingConnection) async {
        guard socket === connection, isRemovingSharedHost(hostID) else { return }
        do {
            try await connection.send(SignalingMessage(.removeSharedHost(hostInstallationID: hostID)))
        } catch {
            if socket === connection { removingSharedHostIDs.remove(hostID) }
        }
    }

    public func dismissShareCodeNotice() {
        shareCodeNotice = nil
    }

    private func sendStoredShareCodes(on connection: any SignalingConnection) {
        guard let credential = account?.credential else { return }
        for entry in storedSharedHostCodes(for: credential).entries {
            send(entry.code, on: connection)
        }
    }

    /// How long the Go service has to answer a share code before the controller stops waiting.
    static let shareCodeAnswerLimit: Duration = .seconds(10)

    private func send(_ code: String, on connection: any SignalingConnection) {
        pendingShareCodes.insert(code)
        let deadline = now() + Self.shareCodeAnswerLimit
        Task { [weak self, sleepUntil] in
            do {
                try await connection.send(SignalingMessage(.useShareCode(code: code)))
            } catch {
                self?.pendingShareCodes.remove(code)
                return
            }
            do { try await sleepUntil(deadline) } catch { return }
            guard let self, pendingShareCodes.remove(code) != nil else { return }
            // The connection may have gone meanwhile; the next one sends the code again.
            if socket === connection, signalingReady {
                shareCodeNotice = "Go 服务没有回应分享码，请稍后再试。"
            }
        }
    }

    /// The codes of this sign-in; codes kept for another sign-in, account or Go service do not count.
    private func storedSharedHostCodes(for credential: StoredDeviceCredential) -> SharedHostCodes {
        if let stored = sharedHostCodes?.load(), stored.belong(to: credential) { return stored }
        return SharedHostCodes(for: credential)
    }

    private func updateSharedHostCodes(_ change: (inout SharedHostCodes) -> Void) {
        guard let credential = account?.credential else { return }
        var codes = storedSharedHostCodes(for: credential)
        change(&codes)
        sharedHostCodes?.save(codes)
    }

    /// Signs the controller out: forgets its device credential, ends the current session and disconnects.
    /// It stays offline until it signs in again.
    public func signOut() async {
        guard let account, !isShuttingDown else { return }
        account.signOut()
        registeredCredential = nil
        mainWindowCredential = nil
        lastHostList = []
        // The share codes belong to the sign-in (DKS-508).
        sharedHostCodes?.clear()
        pendingShareCodes = []
        shareCodeNotice = nil
        // Like quitting: the session end goes out with the close, and nothing reconnects or resumes it.
        let finalMessage = (session?.id ?? reconnection?.sessionIDToEnd).map {
            SignalingMessage(.sessionEnded(sessionID: $0, reason: .peerEnded))
        }
        resumeHostID = nil
        lastConnectedHostID = nil
        pendingSessionEnd = nil
        stopReconnecting()
        if state.active {
            sessionEndedByUser = true
            state = .disconnected(.peerEnded)
        }
        sendSessionEndToHost()
        clearSession()
        let connection = socket
        let task = connectionTask
        connectionTask = nil
        clearSignaling()
        serverStatus = .failed(.signedOut)
        task?.cancel()
        await connection?.close(with: .goingAway, finalMessage: finalMessage)
    }

    /// Closing the session window ends the session like「断开」(DKS-498): the host hears it and nothing reconnects.
    public func sessionWindowClosed() {
        hiddenPictureTimer?.cancel()
        hiddenPictureTimer = nil
        sessionWindowVisible = true
        sessionWindowStaysHidden = false
        fullScreenPicture = nil
        _ = endUserSession()
    }

    private func endUserSession() -> Task<Void, Never>? {
        if state.active { sessionEndedByUser = true }
        sendSessionEndToHost()
        resumeHostID = nil
        lastConnectedHostID = nil
        if reconnectStartedAt != nil {
            if reconnection?.awaitingSessionReply == true, selectedHostBeingRemoved != nil {
                // Keep the socket and let the in-flight request supply the replacement session's ID.
                stopReconnecting(keepingRequest: true)
                return end(.peerEnded)
            }
            if let id = session?.id ?? reconnection?.sessionIDToEnd {
                rememberSessionEnd(id)
            }
            return endReconnect(.peerEnded)
        }
        return end(.peerEnded)
    }

    public func shutdown(afterLastWindowClosed: Bool) async -> String? {
        guard !isShuttingDown else { return nil }
        isShuttingDown = true
        let wasReconnecting = reconnectStartedAt != nil
        let hostToRestore = afterLastWindowClosed && !wasReconnecting ? lastConnectedHostID : nil
        stopReconnecting()
        permissionMonitor?.cancel()
        if signalingReady { recordOnlineHosts(in: hosts) }
        let connection = socket
        let finalMessage: SignalingMessage?
        if let session, sessionEstablishedAt != nil {
            finalMessage = SignalingMessage(.sessionEnded(sessionID: session.id, reason: .peerEnded))
        } else {
            finalMessage = nil
        }
        socket = nil
        session?.closeClipboardTransfer()
        transferPresentation.reset()
        if state.active { state = .disconnected(.controllerDisconnected) }
        if !wasReconnecting, inputChannelState == .open { await releaseInputBeforeShutdown() }
        if sendSessionEndToHost() { await waitForHostToEndSession() }
        clearSession()
        await connection?.close(with: .goingAway, finalMessage: finalMessage)
        connectionTask?.cancel()
        return hostToRestore
    }

    private func releaseInputBeforeShutdown() async {
        stopKeyboardTap()
        let (releaseFinished, completion) = AsyncStream.makeStream(of: Void.self)
        shutdownRelease = (nextInputID, completion)
        // A successful send can still be queued in SCTP. Leave time for the host to echo execution.
        let deadline = now() + .milliseconds(500)
        let timeout = Task { [sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            completion.finish()
        }
        clearInputQueue(enqueueRelease: true)
        flushOrderedInput()

        var waiting = releaseFinished.makeAsyncIterator()
        _ = await waiting.next()
        timeout.cancel()
        shutdownRelease = nil
    }

    /// Tells the host over the open input channel that the user ended the session, so the host ends it
    /// right away even while the Go service is unreachable. Delivery is best effort: if the notice is
    /// lost, the host falls back to ending the session when WebRTC fails.
    @discardableResult
    private func sendSessionEndToHost() -> Bool {
        guard inputChannelState == .open, let peer = session?.peer as? any ControllerSessionPeer else { return false }
        let sent = peer.sendSessionEnd()
        inputLogger.notice("Sent session end over the input channel accepted=\(sent, privacy: .public)")
        return sent
    }

    /// The app exits right after shutdown, so keep the peer open until the host closes its side, which lets
    /// SCTP retransmit a lost notice. A host that is unreachable never closes, so the wait is short.
    private func waitForHostToEndSession() async {
        guard inputChannelState == .open else { return }
        let (hostClosed, completion) = AsyncStream.makeStream(of: Void.self)
        shutdownSessionEnd = completion
        let deadline = now() + .milliseconds(300)
        let timeout = Task { [sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            completion.finish()
        }
        var waiting = hostClosed.makeAsyncIterator()
        _ = await waiting.next()
        timeout.cancel()
        shutdownSessionEnd = nil
    }

    private func end(_ reason: DisconnectReason) -> Task<Void, Never>? {
        guard state.active else { return nil }
        // While a request is pending, its reply supplies the session ID to end.
        guard let id = session?.id else {
            state = .disconnected(reason)
            return nil
        }
        if reason == .peerEnded { rememberSessionEnd(id) }
        finishSession(reason)
        return notifyEnd(id: id, reason: reason)
    }

    private func rememberSessionEnd(_ id: String) {
        guard let selectedHostID else { return }
        pendingSessionEnd = SessionResume(sessionID: id, peerInstallationID: selectedHostID, endReason: .peerEnded)
    }

    private func notifyEnd(id: String, reason: DisconnectReason) -> Task<Void, Never>? {
        guard let socket else { return nil }
        return Task { [weak self] in
            guard self?.socket === socket else { return }
            let reported = reason.reportedToGoService
            try? await socket.send(SignalingMessage(.sessionEnded(sessionID: id, reason: reported)))
        }
    }

    private func clearSession() {
        clearPeer()
        selectedHostID = nil
        sessionRestore = nil
    }

    private func clearPeer() {
        cancelFileDrag()
        iceDisconnection?.cancel()
        iceDisconnection = nil
        isNetworkUnstable = false
        sessionEstablishedAt = nil
        reconnection?.path = nil
        priorSessionIDsUntilInput.removeAll()
        reconnectInputResetPending = false
        pictureReady = false
        statisticsTask?.cancel()
        statisticsTask = nil
        statsReportTask?.cancel()
        statsReportTask = nil
        previousVideoStatistics = nil
        if session != nil { lastSessionDiagnosticsText = sessionDiagnosticsText }
        sessionStatistics = nil
        inputEchoRTTAtChannelClose = nil
        hostVideoSample = nil
        hostCaptureInterruption = nil
        hostDisplayChange = nil
        currentCursor = nil
        cursorImages = CursorImages()
        if inputChannelState != .closed { inputLogger.notice("Closing input channel during session teardown") }
        clearInput()
        let previous = session
        session = nil
        previous?.peer.onInput = nil
        (previous?.peer as? any ControllerSessionPeer)?.onICEConnectivityChange = nil
        previous?.close()
        clipboardSyncStatus = .unavailable
        transferPresentation.reset()
    }
}

@MainActor private struct CursorImages {
    private var images: [String: NSImage] = [:]

    mutating func cursor(for shape: CursorShape) -> NSCursor? {
        if images[shape.hash] == nil, let bytes = shape.image {
            images[shape.hash] = NSImage(data: bytes)
        }
        guard let image = images[shape.hash] else { return nil }
        return NSCursor(image: image, hotSpot: NSPoint(x: shape.hotSpotX, y: shape.hotSpotY))
    }
}
