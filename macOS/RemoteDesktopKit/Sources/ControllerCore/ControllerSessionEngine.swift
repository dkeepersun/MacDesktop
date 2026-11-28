import AppKit
import Observation
import OSLog
import RemoteCore

public enum ControllerMouseEvent {
    case move
    case down(MouseButton, Int)
    case up(MouseButton, Int)
    case scroll(ScrollInput)
}

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    public private(set) var accessKeyError: String?
    public var hostPermissionError: String? {
        guard case let .disconnected(reason) = state else { return nil }
        return switch reason {
        case .hostPermissionsMissing: "主机屏幕录制和辅助功能不可用。请检查两项授权，若屏幕录制已授权，请重启主机。"
        case .hostScreenRecordingMissing: "主机屏幕录制不可用。请检查屏幕录制授权，若已授权，请重启主机。"
        case .hostAccessibilityMissing: "主机缺少辅助功能权限。"
        default: nil
        }
    }
    private let access: any ControllerPermissionAccess
    @ObservationIgnored private var permissionMonitor: Task<Void, Never>?
    public private(set) var accessibilityGranted: Bool
    private var accessibilityRecovery = AccessibilityRecovery.initial
    private var unverifiedAccessibilityGrant = false
    public var accessibilityStatus: PermissionStatus { accessibilityGranted ? .enabled : .disabled }
    public var accessibilityResetInProgress: Bool { accessibilityRecovery == .resetting }
    public var accessibilityResetResult: AccessibilityResetResult? { accessibilityRecovery.result }
    public var accessibilityActions: [PermissionAction] {
        accessibilityRecovery.actions(granted: accessibilityGranted, captureFailed: keyboardTapState == .failed)
    }

    public func requestAccessibility() {
        guard !accessibilityGranted, !accessibilityResetInProgress else { return }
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
    public private(set) var state = SessionState.idle
    public var name: String
    private let installationID: String
    private let makePeer: MakeControllerPeer
    private let makeConnection: (String) -> (any SignalingConnection)?
    private var address: String?
    private var accessKey = ""
    private var connectionTask: Task<Void, Never>?
    private var socket: (any SignalingConnection)?
    private var isShuttingDown = false
    private var selectedHostID: String?
    private var lastConnectedHostID: String?
    private var resumeHostID: String?
    private enum SessionRestore: Equatable { case requested, ready, interrupted(hostID: String) }
    private var sessionRestore: SessionRestore?
    public var sessionHostID: String? { state.active ? selectedHostID : nil }
    public var hasRestoredSessionWindowRequest: Bool { sessionRestore == .ready }
    private var session: SignalingSession?
    private let clipboard: (any Clipboard)?
    private let transferSleep: TransferSleep
    public private(set) var clipboardSyncEnabled: Bool
    public private(set) var clipboardSyncStatus: ClipboardSyncStatus = .unavailable
    public private(set) var clipboardNotice: String?
    @ObservationIgnored private var clipboardNoticeDismissal: Task<Void, Never>?
    private let saveClipboardSyncPreference: (Bool) -> Void
    @ObservationIgnored private var previousVideoStatistics: PeerStatistics.InboundVideo?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var hostVideoSample: (sample: HostVideoDiagnostics, receivedAt: ContinuousClock.Instant)?
    private let renderIntervalSeconds: @MainActor () -> Double?
    private let logVideoDiagnostics: @MainActor (String) -> Void
    public private(set) var sessionStatistics: ControllerSessionStatistics?
    private enum InputChannelState { case connecting, open, closed }
    private var inputChannelState = InputChannelState.closed
    private var pointerChannelOpen = false
    private var pendingMove: (point: CGPoint, modifierFlags: CGEventFlags?)?
    private var lastButtonEventID: UInt64?
    private var lastSentButtonEventID: UInt64?
    private var sentButtons: Set<MouseButton> = []
    private var orderedInput: ArraySlice<InputMessage> = []
    private var inputRetry: Task<Void, Never>?
    private var inputSendBlockedAt: ContinuousClock.Instant?
    private var releaseRetryDelay: Duration = .milliseconds(50)
    private var localButtons: Set<MouseButton> = []
    private var dragEndpoints: [MouseButton: (point: CGPoint, flags: CGEventFlags)] = [:]
    private var nextInputID: UInt64 = 1
    @ObservationIgnored private var shutdownRelease: (eventID: UInt64, completion: AsyncStream<Void>.Continuation)?
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var inputEchoes = InputEchoTracker()
    public var inputEchoRTT: InputEchoRTT? { inputEchoes.summary(at: now()) }
    private let keyboard: any KeyboardEventTap
    private var windowFocused = false
    private var pictureReady = false
    private var keyboardCapturePreferred: Bool
    private let saveKeyboardCapturePreference: (Bool) -> Void
    private var captureSuspended = false
    private enum CapturedKey { case forwarded, suppressUntilKeyUp }
    private var capturedKeys: [PhysicalKey: CapturedKey] = [:]
    private enum KeyboardTapState { case stopped, running, failed }
    private var keyboardTapState = KeyboardTapState.stopped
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

    public func setClipboardSyncEnabled(_ enabled: Bool) {
        guard enabled != clipboardSyncEnabled else { return }
        clipboardSyncEnabled = enabled
        session?.clipboardTransfer?.setEnabled(enabled)
        saveClipboardSyncPreference(enabled)
    }

    private func startKeyboardTap() {
        guard !isShuttingDown, windowFocused, pictureReady, inputChannelState == .open,
              !keyboardCaptureAvailable, accessibilityGranted, !accessibilityResetInProgress,
              orderedInput.first?.action != .releaseAll else { return }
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

    private func receiveKey(_ event: ControllerKeyEvent) -> Bool {
        guard keyboardCaptureAvailable else { return false }
        guard let key = event.key else { return keyboardCaptureActive }
        if !event.isDown {
            guard let captured = capturedKeys.removeValue(forKey: key) else { return false }
            if captured == .forwarded { enqueueOrderedInput(.keyUp(key)) }
            return true
        }
        if key.code == "Escape", event.hasCaptureShortcutModifiers {
            if !event.isRepeat, capturedKeys[key] == nil {
                capturedKeys[key] = .suppressUntilKeyUp
                setKeyboardCapture(!keyboardCaptureActive)
            }
            return true
        }
        if let captured = capturedKeys[key] {
            if captured == .forwarded, event.isRepeat {
                enqueueOrderedInput(.keyDown(key, repeatKey: true))
            }
            return true
        }

        guard keyboardCaptureActive else { return false }
        if !event.isRepeat {
            capturedKeys[key] = .forwarded
            enqueueOrderedInput(.keyDown(key))
        }
        return true
    }

    public static func pictureRect(in viewport: CGSize, aspectRatio: CGFloat) -> CGRect {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0, aspectRatio.isFinite, aspectRatio > 0 else { return .zero }

        let width = min(viewport.width, viewport.height * aspectRatio)
        let height = min(viewport.height, viewport.width / aspectRatio)
        return CGRect(x: (viewport.width - width) / 2, y: (viewport.height - height) / 2, width: width, height: height)
    }

    public func mouse(_ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect) {
        guard !isShuttingDown, inputChannelState != .closed, position.x.isFinite, position.y.isFinite,
              picture.width.isFinite, picture.height.isFinite, picture.width > 0, picture.height > 0,
              picture.minX.isFinite, picture.minY.isFinite else { return }
        if !picture.contains(position) {
            guard case .up(let button, _) = event, localButtons.contains(button) else { return }
        }
        let point = CGPoint(x: min(1, max(0, (position.x - picture.minX) / picture.width)),
                            y: min(1, max(0, (position.y - picture.minY) / picture.height)))
        switch event {
        case .move:
            let flags = localButtons.isEmpty ? nil : capturedModifierFlags()
            if let flags {
                for button in localButtons { dragEndpoints[button] = (point, flags) }
            }
            pendingMove = (point, flags)
        case .down(let button, let count):
            guard count > 0, localButtons.insert(button).inserted else { return }
            if pointerChannelOpen { pendingMove = nil }
            enqueueOrderedInput(.down(button, count, point))
        case .up(let button, let count):
            guard localButtons.remove(button) != nil else { return }
            if pointerChannelOpen { pendingMove = nil }
            let lastDrag = dragEndpoints.removeValue(forKey: button)
            let finalDragFlags = lastDrag.flatMap { drag in
                drag.point == point && drag.flags != capturedModifierFlags() ? drag.flags : nil
            }
            enqueueOrderedInput(.up(button, max(1, count), point), finalDragFlags: finalDragFlags)
        case .scroll(let scroll):
            guard scroll.deltaX.isFinite, scroll.deltaY.isFinite else { return }
            enqueueOrderedInput(.scroll(scroll, at: point))
        }
    }

    private func capturedModifierFlags() -> CGEventFlags {
        capturedKeys.reduce(into: CGEventFlags()) { flags, captured in
            if captured.value == .forwarded, let modifier = KeyboardModifier.matching(captured.key) {
                flags.formUnion(modifier.flags)
            }
        }
    }

    public func releaseInput() {
        guard !isShuttingDown, inputChannelState != .closed else { return }
        cancelPendingInput()
        flushOrderedInput()
    }

    private func cancelPendingInput() {
        clearInputQueue(enqueueRelease: true)
        // Match local key-ups with their captured key-downs after capture is toggled off.
        capturedKeys = capturedKeys.mapValues { _ in .suppressUntilKeyUp }
    }

    private func enqueueOrderedInput(_ action: InputMessage.Action, finalDragFlags: CGEventFlags? = nil) {
        if !pointerChannelOpen, let pendingMove {
            // Keep the flags in case the queued move is promoted to pointer before it is sent.
            orderedInput.append(InputMessage(nextInputID, move: pendingMove.point, modifierFlags: pendingMove.modifierFlags))
            nextInputID += 1
            self.pendingMove = nil
        }
        let message: InputMessage
        if let finalDragFlags, case let .up(button, count, point) = action {
            message = InputMessage(nextInputID, mouseUp: button, clickCount: count, at: point,
                                   finalDragModifierFlags: finalDragFlags)
            nextInputID += 1
        } else {
            message = makeInput(action)
        }
        if action.changesMouseButtons { lastButtonEventID = message.eventID }
        orderedInput.append(message)
        flushOrderedInput()
    }

    private func makeInput(_ action: InputMessage.Action) -> InputMessage {
        defer { nextInputID += 1 }
        return InputMessage(nextInputID, action)
    }

    private func flushOrderedInput() {
        guard inputChannelState == .open else { return }
        while let message = orderedInput.first {
            let action = message.action
            // Display frames and newly queued input must respect the release backoff.
            if action == .releaseAll, inputRetry != nil { return }
            // Keep the legacy input wire format for fallback moves.
            let sent = if case .move(let point) = action {
                sendInput(InputMessage(message.eventID, .move(point)))
            } else {
                sendInput(message)
            }
            guard inputChannelState == .open else { return }
            if sent {
                inputSendBlockedAt = nil
                orderedInput.removeFirst()
                switch action {
                case let .down(button, _, _):
                    sentButtons.insert(button)
                    lastSentButtonEventID = message.eventID
                case let .up(button, _, _):
                    sentButtons.remove(button)
                    lastSentButtonEventID = message.eventID
                case .releaseAll:
                    if !sentButtons.isEmpty {
                        sentButtons.removeAll()
                        lastSentButtonEventID = message.eventID
                    }
                    startKeyboardTap()
                default:
                    break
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
                cancelPendingInput()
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
        flushOrderedInput()
        guard !isShuttingDown, inputChannelState != .closed, let pendingMove,
              let peer = session?.peer as? any ControllerSessionPeer else { return }
        let sent: Bool
        if pointerChannelOpen {
            sent = peer.sendPointer(InputMessage(nextInputID, move: pendingMove.point, afterButtonEventID: lastButtonEventID,
                                                 modifierFlags: pendingMove.modifierFlags))
        } else {
            guard inputChannelState == .open, orderedInput.isEmpty, peer.hasInputBufferCapacity else { return }
            sent = sendInput(InputMessage(nextInputID, .move(pendingMove.point)))
        }
        if sent {
            nextInputID += 1
            self.pendingMove = nil
        }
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

    private func sendInput(_ message: InputMessage) -> Bool {
        guard let peer = session?.peer else { return false }
        inputEchoes.beginSend(message, at: now())
        let sent = peer.sendInput(message)
        inputEchoes.finishSend(accepted: sent)
        inputLogger.debug("sendInput type=\(message.typeName, privacy: .public) eventID=\(message.eventID, privacy: .public) accepted=\(sent, privacy: .public)")
        return sent
    }

    private func clearInput() {
        inputChannelState = .closed
        pointerChannelOpen = false
        lastButtonEventID = nil
        lastSentButtonEventID = nil
        sentButtons.removeAll()
        shutdownRelease?.completion.finish()
        inputEchoes = InputEchoTracker()
        captureSuspended = false
        stopKeyboardTap()
        keyboardTapState = .stopped
        clearInputQueue()
    }

    private func clearInputQueue(enqueueRelease: Bool = false) {
        // A pending release already covers the inputs this cancellation discards.
        let existingRelease = orderedInput.first.flatMap { $0.action == .releaseAll ? $0 : nil }
        if !enqueueRelease || existingRelease == nil {
            inputRetry?.cancel()
            inputRetry = nil
            inputSendBlockedAt = nil
            releaseRetryDelay = .milliseconds(50)
        }
        pendingMove = nil
        orderedInput = []
        if enqueueRelease {
            let release = makeInput(.releaseAll)
            // Queued button events were discarded. Wait for this release only if a sent press is still held.
            lastButtonEventID = sentButtons.isEmpty ? lastSentButtonEventID : release.eventID
            orderedInput.append(release)
        }
        localButtons.removeAll()
        dragEndpoints.removeAll()
    }

    public init(
        name: String, installationID: String, makePeer: @escaping MakeControllerPeer,
        access: any ControllerPermissionAccess = SystemControllerPermissionAccess(),
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:),
        keyboard: any KeyboardEventTap = QuartzKeyboardEventTap(),
        keyboardCapturePreferred: Bool = true,
        saveKeyboardCapturePreference: @escaping (Bool) -> Void = { _ in },
        now: @escaping () -> ContinuousClock.Instant = { .now },
        savedHostID: String? = nil,
        resumeHostID: String? = nil,
        renderIntervalSeconds: @escaping @MainActor () -> Double? = { nil },
        logVideoDiagnostics: (@MainActor (String) -> Void)? = nil,
        clipboard: (any Clipboard)? = nil,
        transferSleep: @escaping TransferSleep = { try await Task.sleep(for: $0) },
        clipboardSyncEnabled: Bool = true,
        saveClipboardSyncPreference: @escaping (Bool) -> Void = { _ in }
    ) {
        self.access = access
        accessibilityGranted = access.accessibilityGranted
        self.name = name
        self.installationID = installationID
        self.makePeer = makePeer
        self.makeConnection = makeConnection
        self.keyboard = keyboard
        self.keyboardCapturePreferred = keyboardCapturePreferred
        self.saveKeyboardCapturePreference = saveKeyboardCapturePreference
        self.now = now
        self.renderIntervalSeconds = renderIntervalSeconds
        let videoLogger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "video")
        self.logVideoDiagnostics = logVideoDiagnostics ?? { message in
            videoLogger.notice("\(message, privacy: .public)")
        }
        lastConnectedHostID = savedHostID
        self.resumeHostID = resumeHostID ?? savedHostID
        self.clipboard = clipboard
        self.transferSleep = transferSleep
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.saveClipboardSyncPreference = saveClipboardSyncPreference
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
        clipboardNoticeDismissal?.cancel()
    }

    public func connect(to address: String, accessKey: String = "", retryRejectedAccessKey: Bool = false) {
        guard !isShuttingDown else { return }
        let retrying = retryRejectedAccessKey && accessKeyError != nil
        guard retrying || self.address != address || !self.accessKey.utf8.elementsEqual(accessKey.utf8) else { return }
        self.address = address
        self.accessKey = accessKey
        accessKeyError = nil
        hosts = []
        socket = nil
        if state.active { state = .disconnected(.controllerDisconnected) }
        clearSession()
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled, !isShuttingDown else { return }
            defer {
                if state.active { state = .disconnected(.networkInterrupted) }
                clearSession()
                hosts = []
                socket = nil
                // Retain rejected settings until they change. A cancelled task no longer owns them.
                if !Task.isCancelled, accessKeyError == nil { self.address = nil }
            }
            guard let connection = makeConnection(address) else { return }
            socket = connection
            do {
                try await connection.run(registering: {
                    try await connection.send(ControllerSignaling.registration(
                        name: self.name, installationID: self.installationID, accessKey: accessKey.isEmpty ? nil : accessKey
                    ))
                }, receiving: { message in
                    try await self.receive(message, from: connection)
                })
            } catch SignalingExit.accessDenied {
                if !Task.isCancelled { accessKeyError = "访问密钥无效" }
            } catch {
                if !Task.isCancelled {
                    logger.error("控制端信令失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func requestSession(with host: Device) async throws -> Bool {
        try await requestSession(with: host, restoring: false)
    }

    private func onlineHost(withID installationID: String) -> Device? {
        hosts.first { $0.installationID == installationID && $0.online }
    }

    private func requestSession(with host: Device, restoring: Bool) async throws -> Bool {
        guard let socket, host.role == .host, host.online, onlineHost(withID: host.installationID) != nil else { return false }
        if let selectedHostID {
            guard state.active, selectedHostID == host.installationID else { return false }
            if !restoring { sessionRestore = nil }
            return true
        }
        state = .connecting
        selectedHostID = host.installationID
        sessionRestore = restoring ? .requested : nil
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket {
                state = .disconnected(.networkInterrupted)
                selectedHostID = nil
                sessionRestore = nil
                logger.error("控制端会话请求失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func receive(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        guard socket === connection else { return }
        switch message.payload {
        case let .deviceList(devices):
            hosts = devices.filter { $0.role == .host }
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
        case let .sessionStarted(id, iceServers, _) where selectedHostID != nil && session == nil:
            guard state.active else {
                clearSession()
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .peerEnded)))
                return
            }
            do {
                let peer = try makePeer(iceServers, .h264)
                let current = SignalingSession(id: id, peer: peer)
                session = current
                current.installClipboardTransfer(clipboard: clipboard, role: .controller,
                                                 enabled: clipboardSyncEnabled, sleep: transferSleep) {
                    [weak self, weak current] event in
                    guard let self, let current, session === current else { return }
                    switch event {
                    case let .statusChanged(status):
                        clipboardSyncStatus = status
                        if status != .enabled { dismissClipboardNotice() }
                    case .clipboardTooLarge:
                        showClipboardNotice("剪贴板内容超过 20 MB，未同步")
                    case .clipboardTooManyItems:
                        showClipboardNotice("剪贴板项目过多，未同步")
                    }
                }
                inputChannelState = .connecting
                peer.onPointer = { [weak self, weak current] event in
                    guard let self, let current, self.session === current else { return }
                    switch event {
                    case .opened:
                        pointerChannelOpen = true
                        if pendingMove == nil,
                           let latest = orderedInput.last(where: {
                               if case .move = $0.action { return true }
                               return $0.action.changesMouseButtons
                           }), case .move(let point) = latest.action {
                            pendingMove = (point, latest.modifierFlags)
                        }
                        orderedInput.removeAll { if case .move = $0.action { true } else { false } }
                    case .closed:
                        pointerChannelOpen = false
                    case .message, .hostVideoDiagnostics:
                        break
                    }
                }
                peer.onInput = { [weak self, weak current] event in
                    guard let self, let current, self.session === current else { return }
                    switch event {
                    case .opened where inputChannelState == .connecting:
                        inputChannelState = .open
                        lastConnectedHostID = selectedHostID
                        inputLogger.notice("Input channel opened")
                        flushOrderedInput()
                        startKeyboardTap()
                    case .closed:
                        inputLogger.notice("WebRTC reported input channel closed")
                        hostVideoSample = nil
                        clearInput()
                    case .hostVideoDiagnostics(let sample) where inputChannelState == .open:
                        hostVideoSample = (sample, now())
                    case .message(let message) where inputChannelState == .open:
                        switch message.action {
                        case .echo:
                            inputLogger.debug("Received inputEcho eventID=\(message.eventID, privacy: .public)")
                            inputEchoes.receive(message.eventID, at: now())
                            if let shutdownRelease, shutdownRelease.eventID == message.eventID {
                                shutdownRelease.completion.finish()
                            }
                        case .notExecuted:
                            inputLogger.debug("Received inputNotExecuted eventID=\(message.eventID, privacy: .public)")
                            inputEchoes.discardUnexecuted(message.eventID)
                        default:
                            break
                        }
                    default:
                        break
                    }
                }
                peer.onCursor = { [weak self, weak current] shape in
                    guard let self, let current, self.session === current else { return }
                    if let cursor = cursorImages.cursor(for: shape) { currentCursor = cursor }
                }
                current.observePath { [weak self, weak current] path in
                    guard let self, !isShuttingDown, let current, self.session === current else { return }
                    switch path {
                    case .direct: self.state = .direct
                    case .relay: self.state = .relay
                    case .connecting: self.state = .connecting
                    case .failed: await self.end(.networkInterrupted)?.value
                    }
                }
                startStatisticsSampling(for: current)
                if sessionRestore == .requested { sessionRestore = .ready }
            } catch {
                finishSession(.networkInterrupted)
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
            }
        case let .sessionRejected(reason) where session == nil && selectedHostID != nil:
            if state.active {
                finishSession(reason)
            } else {
                clearSession()
            }
        case let .offer(id, sdp) where session?.id == id:
            session?.receiveDescription(sdp, type: .offer, send: connection.send) { [weak self] in
                await self?.end(.networkInterrupted)?.value
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, reason) where session?.id == id:
            finishSession(reason)
        default:
            break
        }
    }

    public func takeRestoredSessionWindowRequest() -> Bool {
        guard hasRestoredSessionWindowRequest else { return false }
        sessionRestore = nil
        return true
    }

    private func finishSession(_ reason: DisconnectReason) {
        let restoringHostID = sessionRestore == nil ? nil : selectedHostID
        let hostWentOffline = restoringHostID.map {
            reason == .hostDisconnected || (reason == .networkInterrupted && onlineHost(withID: $0) == nil)
        } ?? false
        state = hostWentOffline ? .idle : .disconnected(reason)
        clearSession()
        if let restoringHostID, reason == .networkInterrupted, !hostWentOffline {
            // The device list may confirm that the host went offline after either peer reported a failure.
            sessionRestore = .interrupted(hostID: restoringHostID)
        }
    }

    public func disconnect() async {
        await endUserSession()?.value
    }

    public func sessionWindowClosed() {
        _ = endUserSession()
    }

    private func endUserSession() -> Task<Void, Never>? {
        resumeHostID = nil
        lastConnectedHostID = nil
        return end(.peerEnded)
    }

    public func shutdown(afterLastWindowClosed: Bool) async -> String? {
        guard !isShuttingDown else { return nil }
        isShuttingDown = true
        let hostToRestore = afterLastWindowClosed ? lastConnectedHostID : nil
        permissionMonitor?.cancel()
        let connection = socket
        socket = nil
        session?.closeClipboardTransfer()
        if state.active { state = .disconnected(.controllerDisconnected) }
        if inputChannelState == .open { await releaseInputBeforeShutdown() }
        clearSession()
        // The Go service ends the session when the controller's WebSocket closes.
        await connection?.close(with: .goingAway)
        connectionTask?.cancel()
        return hostToRestore
    }

    private func releaseInputBeforeShutdown() async {
        stopKeyboardTap()
        clearInputQueue(enqueueRelease: true)
        guard let release = orderedInput.first else { return }
        let (releaseFinished, completion) = AsyncStream.makeStream(of: Void.self)
        shutdownRelease = (release.eventID, completion)
        // A successful send can still be queued in SCTP. Leave time for the host to echo execution.
        let deadline = ContinuousClock.now + .milliseconds(500)
        let timeout = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            completion.finish()
        }
        flushOrderedInput()

        var waiting = releaseFinished.makeAsyncIterator()
        _ = await waiting.next()
        timeout.cancel()
        shutdownRelease = nil
    }

    private func end(_ reason: DisconnectReason) -> Task<Void, Never>? {
        guard state.active else { return nil }
        // While a request is pending, its reply supplies the session ID to end.
        guard let id = session?.id else {
            state = .disconnected(reason)
            return nil
        }
        finishSession(reason)
        guard let socket else { return nil }
        return Task { [weak self] in
            guard self?.socket === socket else { return }
            try? await socket.send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
        }
    }

    private func clearSession() {
        pictureReady = false
        statisticsTask?.cancel()
        statisticsTask = nil
        previousVideoStatistics = nil
        sessionStatistics = nil
        hostVideoSample = nil
        currentCursor = nil
        cursorImages = CursorImages()
        if inputChannelState != .closed { inputLogger.notice("Closing input channel during session teardown") }
        clearInput()
        session?.peer.onInput = nil
        session?.peer.onPointer = nil
        session?.close()
        session = nil
        selectedHostID = nil
        sessionRestore = nil
    }

    private func showClipboardNotice(_ message: String) {
        clipboardNoticeDismissal?.cancel()
        clipboardNotice = message
        clipboardNoticeDismissal = Task { [weak self, transferSleep] in
            do { try await transferSleep(.seconds(3)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            clipboardNotice = nil
            clipboardNoticeDismissal = nil
        }
    }

    private func dismissClipboardNotice() {
        clipboardNoticeDismissal?.cancel()
        clipboardNoticeDismissal = nil
        clipboardNotice = nil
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
