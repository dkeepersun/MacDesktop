import Observation
import RemoteCore

public enum DisplayCaptureError: Error {
    case screenRecordingDenied
}

@MainActor public protocol DisplayCapture: AnyObject {
    func checkScreenRecording() async throws
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var permissions: HostPermissions
    public private(set) var requestedScreenRecording = false
    private let access: any HostPermissionAccess
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?
    @ObservationIgnored private var permissionMonitor: Task<Void, Never>?
    @ObservationIgnored private var screenCheck: Task<Void, Never>?
    @ObservationIgnored private var screenCheckGeneration: UInt64 = 0
    @ObservationIgnored private var captureCheckGeneration: UInt64?

    public init(
        capture: any DisplayCapture, access: any HostPermissionAccess,
        makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage
    ) {
        self.access = access
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
        permissions = HostPermissions(
            screenRecording: access.screenRecordingGranted ? .checking : .missing,
            accessibility: access.accessibilityGranted
        )
        schedulePermissionCheck()
        permissionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                self?.schedulePermissionCheck()
            }
        }
    }

    deinit {
        permissionMonitor?.cancel()
        screenCheck?.cancel()
    }

    public func requestPermission(_ permission: PrivacySettings) {
        if permission == .screenRecording { requestedScreenRecording = true }
        access.requestAuthorization(permission)
        access.openSettings(permission.url)
        schedulePermissionCheck()
    }

    public func refreshPermissions() async {
        schedulePermissionCheck()
        await screenCheck?.value
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil:
            schedulePermissionCheck()
            if permissions.accessibility && permissions.screenRecording == .checking {
                await screenCheck?.value
                guard session == nil else { return }
            }
            if let reason = permissions.unavailablePermissionReason {
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
                return
            }
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            if permissions.screenRecording == .checking {
                invalidateScreenCheck()
                captureCheckGeneration = screenCheckGeneration
            }
            let generation = screenCheckGeneration
            defer {
                if captureCheckGeneration == generation { captureCheckGeneration = nil }
            }
            do {
                try await capture.start(sendingTo: sink)
            } catch DisplayCaptureError.screenRecordingDenied {
                recordCaptureResult(.needsRestart, generation: generation)
                await close()
                let reason: DisconnectReason = permissions.accessibility
                    ? .hostScreenRecordingMissing : .hostPermissionsMissing
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
                return
            }
            if permissions.screenRecording == .checking {
                recordCaptureResult(.available, generation: generation)
            }
            let offer = try await peer.makeOffer()
            try await session.announce(offer, type: .offer, send: send)
        case let .answer(id, sdp) where session?.id == id:
            try await session?.setRemoteDescription(sdp, type: .answer)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id:
            await close()
        default:
            break
        }
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func close() async {
        guard let session else { return }
        await capture.stop()
        session.close()
        self.session = nil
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
        screenCheck = Task { [weak self, capture] in
            let outcome: HostPermissions.ScreenRecording
            do {
                try await capture.checkScreenRecording()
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
    }

    private func invalidateScreenCheck() {
        screenCheckGeneration &+= 1
        screenCheck?.cancel()
        screenCheck = nil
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
        if current != permissions { permissions = current }
    }
}
