import AppKit
import ControllerCore
import CoreGraphics
import CoreVideo
import Foundation
import HostCore
import Network
import OSLog
import RemoteCore
import Security
import Synchronization
import SwiftUI
import Testing
import TestSupport
@preconcurrency import WebRTC

@Test(.timeLimit(.minutes(1))) @MainActor func serverStatusWaitsForRegistrationAndRecoversAfterConnectionFails() async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let refused = FakeSignalingConnection()
    let recovered = FakeSignalingConnection()
    var connections = [original, refused, recovered].makeIterator()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        for connection in [original, refused, recovered] { connection.finish() }
    }

    controller.connect(to: "https://remote.example:9443")
    try await original.waitForRegistration()
    #expect(controller.serverStatus == .reconnecting)
    try await original.deliver(SignalingMessage(.deviceList([])))
    #expect(controller.serverStatus == .connected("remote.example"))

    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    clock.advance(to: 1)
    try await refused.waitForRegistration()
    refused.finish(throwing: NWError.posix(.ECONNREFUSED))
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.network(.connectionRefused)) })
    clock.advance(to: 9)
    try await recovered.waitForRegistration()
    #expect(controller.serverStatus == .reconnecting)
    try await recovered.deliver(SignalingMessage(.deviceList([])))
    #expect(controller.serverStatus == .connected("remote.example"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func replacingSignalingWaitsForOldConnectionAndClosesItsSession() async throws {
    let first = FakeSignalingConnection()
    let peer = AnswerPeer()
    let superseded = FakeSignalingConnection {
        Issue.record("Superseded connection started")
    }
    let second = FakeSignalingConnection {
        #expect(first.ended)
        #expect(peer.closed)
    }
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { address in
            if address == "first" { return first }
            return address == "second" ? second : superseded
        }
    )
    defer {
        first.finish()
        superseded.finish()
        second.finish()
    }

    controller.connect(to: "first")
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    controller.name = "改名后的控制端"
    controller.connect(to: "superseded")
    controller.connect(to: "second")
    #expect(controller.hosts.isEmpty)
    try await second.waitForRegistration()
    #expect(first.ended)
    #expect(controller.state == .disconnected(.controllerDisconnected))
    #expect(peer.closed)
    #expect(second.sent == [ControllerSignaling.registration(name: "改名后的控制端", installationID: "install-1")])

    try await second.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.serverStatus == .connected("second"))
    controller.connect(to: "second")
    #expect(controller.hosts == [host])
}

private enum PreviousAddressState: CaseIterable {
    case establishedSession, waitingToRestore, replacedBeforeRestoring
}

@Test(.timeLimit(.minutes(1)), arguments: PreviousAddressState.allCases)
@MainActor private func changingServerAddressWaitsForAManualConnection(previousState: PreviousAddressState) async throws {
    let first = FakeSignalingConnection()
    let firstRetry = FakeSignalingConnection()
    let second = FakeSignalingConnection()
    let reopened = FakeSignalingConnection()
    var oldConnections = [first, firstRetry].makeIterator()
    let peer = AnswerPeer()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { $0 == "first" ? oldConnections.next() : second },
        savedHostID: previousState == .establishedSession ? nil : host.installationID
    )
    defer {
        first.finish()
        firstRetry.finish()
        second.finish()
        reopened.finish()
    }
    controller.connect(to: "first")
    try await first.waitForRegistration()
    switch previousState {
    case .establishedSession:
        try await first.deliver(SignalingMessage(.deviceList([host])))
        try #require(await controller.requestSession(with: host))
        try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
        controller.setSessionPictureReady(true)
    case .waitingToRestore:
        break
    case .replacedBeforeRestoring:
        first.finish(throwing: .replaced)
        try #require(await waitFor(loopbackHangLimit) { !firstRetry.sent.isEmpty })
    }

    controller.connect(to: "second")
    try await second.waitForRegistration()
    try await second.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.serverStatus == .connected("second"))
    #expect(second.requestedHosts.isEmpty)
    if previousState == .establishedSession { #expect(peer.closed) }

    let savedHost = await controller.shutdown(afterLastWindowClosed: true)
    #expect(savedHost == nil)
    let newController = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in reopened }, savedHostID: savedHost
    )
    newController.connect(to: "second")
    try await reopened.waitForRegistration()
    try await reopened.deliver(SignalingMessage(.deviceList([host])))
    #expect(reopened.requestedHosts.isEmpty)
    try #require(await newController.requestSession(with: host))
    #expect(reopened.requestedHosts == [host.installationID])
}

@Test(.timeLimit(.minutes(1))) @MainActor func changingServerAddressRecoversFromALateRegistration() async throws {
    let clock = ReconnectClock()
    let oldAddress = FakeSignalingConnection()
    let closeReply = AsyncStream<Void>.makeStream()
    var waitingForClose = false
    oldAddress.waitForCloseReply = {
        waitingForClose = true
        var replies = closeReply.stream.makeAsyncIterator()
        _ = await replies.next()
    }
    let newAddress = FakeSignalingConnection()
    let retry = FakeSignalingConnection()
    var newConnections = [newAddress, retry].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { address in
            if address == "old" { return oldAddress }
            #expect(address == "new")
            return newConnections.next()
        },
        now: { clock.now }, sleepUntil: clock.sleep, savedHostID: host.installationID
    )
    defer {
        for connection in [oldAddress, newAddress, retry] { connection.finish() }
        closeReply.continuation.finish()
    }

    controller.connect(to: "old")
    try await oldAddress.waitForRegistration()
    controller.connect(to: "new")
    try #require(await waitFor(loopbackHangLimit) { waitingForClose })
    #expect(newAddress.sent.isEmpty)
    clock.advance(to: 1)
    try await newAddress.waitForRegistration()
    #expect(oldAddress.aborted)
    try await newAddress.deliver(list)
    #expect(controller.serverStatus == .connected("new"))
    #expect(controller.hosts == [host])
    #expect(newAddress.requestedHosts.isEmpty)

    clock.advance(to: 30)
    // The Go service handles the old address's registration after the new address's.
    newAddress.finish(throwing: .replaced)
    try #require(await waitFor(loopbackHangLimit) { !retry.sent.isEmpty })
    #expect(controller.serverStatus == .reconnecting)
    #expect(controller.hosts == [host])
    #expect(try await controller.requestSession(with: host) == false)
    #expect(retry.requestedHosts.isEmpty)
    try await retry.deliver(list)
    #expect(controller.serverStatus == .connected("new"))
    #expect(controller.hosts == [host])
    #expect(retry.requestedHosts.isEmpty)
    try #require(await controller.requestSession(with: host))
    #expect(retry.requestedHosts == [host.installationID])
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (NWError.dns(-65538) as any Error, ServerConnectionFailure.network(.addressResolution)),
    // A reset connection or a lost network now counts as interrupted, as on the host (DKS-541).
    (NWError.posix(.ECONNRESET) as any Error, .network(.interrupted)),
    (NWError.posix(.ENETUNREACH) as any Error, .network(.interrupted)),
    // The Go service closed the connection itself, with its English close reason (DKS-577).
    (SignalingCloseError(reason: "invalid signaling message", code: .protocolCode(.policyViolation)) as any Error,
     .network(.signalingRefused)),
    (SignalingCloseError(reason: "could not save device registration", code: .protocolCode(.internalServerError))
        as any Error, .network(.serviceError)),
    // Not signed in: the Go service tells the controller to sign in (D-10).
    (SignalingExit.accountRequired as any Error, .accountRequired),
])
@MainActor func serverStatusReportsTheRegistrationFailure(error: any Error, expected: ServerConnectionFailure) async throws {
    let connection = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connection }
    )
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    connection.finish(throwing: error)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(expected) })
    #expect(controller.hosts.isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: [
    ("0.2" as String?, "请升级到 0.2 或更高版本"), (nil, "请升级到最新版本"),
])
@MainActor func upgradeRequiredShowsThePromptAndStopsReconnecting(minimumAppVersion: String?, shown: String) async throws {
    let connection = FakeSignalingConnection()
    let clock = ReconnectClock()
    var attempts = 0
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in
            attempts += 1
            return attempts == 1 ? connection : FakeSignalingConnection()
        },
        now: { clock.now }, sleepUntil: clock.sleep
    )
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    connection.finish(throwing: .upgradeRequired(minimumAppVersion: minimumAppVersion))
    let failure = ServerConnectionFailure.upgradeRequired(minimumAppVersion: minimumAppVersion)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(failure) })
    // The main window's server row shows this reason.
    #expect(failure.localizedDescription == shown)

    // A retryable failure before the first device list would reconnect after 8 seconds.
    clock.advance(to: 60)
    controller.connect(to: "server")
    try await Task.sleep(for: .milliseconds(50))
    #expect(attempts == 1)
    #expect(controller.serverStatus == .failed(failure))
}

@Test(.timeLimit(.minutes(1))) @MainActor func unknownSessionEndReasonIsShownAsAGenericReason() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let ended = #"{"type":"sessionEnded","sessionId":"session-1","reason":"hostScreenLocked"}"#
    try await fixture.connection.deliver(JSONDecoder().decode(SignalingMessage.self, from: Data(ended.utf8)))
    #expect(fixture.controller.state == .disconnected(.other))
    #expect(fixture.controller.state.label == "已断开（其他原因）")
    #expect(fixture.controller.hostPermissionError == nil)
    #expect(fixture.controller.serverStatus == .connected("server"))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (errSSLUnknownRootCert, "证书验证失败"),
    (errSSLPeerProtocolVersion, "TLS 握手失败"),
])
@MainActor func tlsFailuresExplainTheCauseInServerStatusAndConnectionTest(
    status: OSStatus, expectedReason: String
) async throws {
    let live = FakeSignalingConnection(upgradesWebSocket: false)
    let probe = FakeSignalingConnection(upgradesWebSocket: false)
    let clock = ReconnectClock()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { $0 == "live" ? live : probe }, now: { clock.now }, sleepUntil: clock.sleep
    )
    let error = NWError.tls(status)
    live.finish(throwing: error)
    probe.finish(throwing: error)

    controller.connect(to: "live")
    try #require(await waitFor(loopbackHangLimit) {
        if case .failed = controller.serverStatus { return true }
        return false
    })
    if case let .failed(reason) = controller.serverStatus {
        #expect(reason.localizedDescription == expectedReason)
    }

    let reason = await #expect(throws: ServerConnectionFailure.self) {
        try await controller.testConnection(to: "draft", name: "MacBook")
    }
    #expect(reason?.localizedDescription == expectedReason)
    #expect(probe.aborted)
}

@Test(.timeLimit(.minutes(1))) @MainActor func serverStatusTimesOutWhenTheWebSocketUpgradeStalls() async throws {
    let upgradeAttempts = AsyncStream.makeStream(of: Void.self)
    let connection = FakeSignalingConnection(upgradesWebSocket: false) {
        upgradeAttempts.continuation.yield()
    }
    defer { connection.finish() }
    let clock = ReconnectClock()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connection }, now: { clock.now }, sleepUntil: clock.sleep
    )

    controller.connect(to: "server")
    var attempts = upgradeAttempts.stream.makeAsyncIterator()
    try #require(await attempts.next() != nil)
    #expect(controller.serverStatus == .reconnecting)
    clock.advance(to: 8)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.network(.timeout)) })
    if case let .failed(reason) = controller.serverStatus {
        #expect(reason.localizedDescription == "连接超时")
    }
    #expect(connection.sent.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func connectionTestWaitsForRegistrationWithoutReplacingTheLiveSocket() async throws {
    let live = FakeSignalingConnection()
    let probe = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { $0 == "live" ? live : probe }
    )
    defer {
        live.finish()
        probe.finish()
    }
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    controller.connect(to: "live")
    try await live.waitForRegistration()
    try await live.deliver(SignalingMessage(.deviceList([host])))

    let result = Task { try await controller.testConnection(to: "draft", name: "Draft name") }
    defer { result.cancel() }
    try await probe.waitForRegistration()
    #expect(probe.sent == [SignalingMessage(.registerControllerTest(name: "Draft name", installationID: "install-1"))])

    try await probe.deliver(SignalingMessage(.sessionRejected(reason: .hostBusy)))
    #expect(!probe.aborted)
    try await probe.deliver(SignalingMessage(.deviceList([])))
    try await result.value
    #expect(probe.aborted)
    #expect(!live.ended)
    #expect(controller.hosts == [host])
    #expect(controller.serverStatus == .connected("live"))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    ServerConnectionFailure.invalidAddress, .accountRequired, .network(.timeout),
])
@MainActor func connectionTestReportsFailureAndClosesTheSocket(expected: ServerConnectionFailure) async throws {
    let clock = ReconnectClock()
    let probe = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in expected == .invalidAddress ? nil : probe },
        now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { probe.finish() }
    let result = Task { try await controller.testConnection(to: "draft", name: "MacBook") }
    defer { result.cancel() }
    if expected != .invalidAddress {
        try await probe.waitForRegistration()
        if expected == .accountRequired { probe.finish(throwing: .accountRequired) }
        else { clock.advance(to: 8) }
    }
    await #expect(throws: expected) { try await result.value }
    #expect(probe.aborted == (expected != .invalidAddress))
}

/// A session window that stands in for the key, visible window. Only tests gated by `WindowTests`
/// put it on screen (DKS-526); the others send it keys and button actions while it stays off screen.
@MainActor private final class FocusedSessionTestWindow: SessionWindow {
    var onToggleFullScreen: (() -> Void)?
    var onMoveWindow: (() -> Void)?
    var keepsRequestedFrame = false
    private(set) var closed = false

    override var isKeyWindow: Bool { true }

    // A real minimize makes AppKit end the Swift Testing process, so this window
    // stands in for the Dock. The separate AppKit test app minimizes for real.
    private var inDock = false
    override var isMiniaturized: Bool { inDock }
    override var occlusionState: NSWindow.OcclusionState { inDock ? [] : .visible }

    override func miniaturize(_ sender: Any?) {
        inDock = true
        windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: self))
    }

    override func deminiaturize(_ sender: Any?) {
        inDock = false
        windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: self))
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Keep the test window's logical size when Seatbelt has no display.
        guard screen != nil, !keepsRequestedFrame else { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    // A real full-screen Space or window drag would take over the screen and the mouse.
    override func toggleFullScreen(_ sender: Any?) { onToggleFullScreen?() }

    override func performDrag(with event: NSEvent) { onMoveWindow?() }

    override func close() {
        closed = true
        super.close()
    }
}

private struct TestSessionVideoSurface: NSViewRepresentable {
    // Keep the native view layer under the mouse surface without requiring Metal in the sandbox.
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@Suite(.serialized)
@MainActor private struct SessionWindowTests {
    // AppKit delivers mouse events only to a window on screen.
    @Test(.timeLimit(.minutes(1)),
          .enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1"),
          arguments: SessionZoom.allCases)
    func sessionWindowForwardsPictureClickToHost(zoom: SessionZoom) async throws {
        let clock = ReconnectClock()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let log = RollingDebugLog(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try await ControllerFixture(
            keyboardCapturePreferred: false, now: { clock.now }, sleepUntil: clock.sleep, diagnosticDebugLog: log
        )
        defer {
            fixture.peer.onICEConnectivityChange?(.restored)
            fixture.connection.finish()
        }
        try await fixture.startSession(openInput: true)
        let video = WebRTCVideo()
        video.onPictureReadyChanged = { fixture.controller.setSessionPictureReady($0) }
        // Supply a decoded picture through the adapter while the session fixture records input.
        WebRTCSessionFactory.initializeWebRTC()
        let vp8Factory = RTCPeerConnectionFactory(
            encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
        )
        let sender = try WebRTCSessionFactory(factory: vp8Factory).makePeer(iceServers: [], codec: .h264)
        defer { sender.close() }
        let receiver = try WebRTCSessionFactory(factory: vp8Factory, video: video).makePeer(iceServers: [], codec: .h264)
        defer { receiver.close() }
        let sink = try sender.addSharedDisplayTrack(configuration: .lan)
        try await receiver.setRemoteDescription(sender.makeOffer(), type: .offer)
        try await sender.setRemoteDescription(receiver.makeAnswer(), type: .answer)
        let senderICE = Task { for await candidate in sender.localCandidates { try await receiver.addRemoteCandidate(candidate) } }
        let receiverICE = Task { for await candidate in receiver.localCandidates { try await sender.addRemoteCandidate(candidate) } }
        defer { senderICE.cancel(); receiverICE.cancel() }

        let frame = try makeTestFrame(width: 800, height: 600)
        try #require(await waitFor(loopbackHangLimit, interval: .milliseconds(33)) {
            if video.frameSize == CGSize(width: 800, height: 600) { return true }
            sink.capture(frame, timestampNanoseconds: Int64(DispatchTime.now().uptimeNanoseconds))
            return false
        })
        if zoom == .fit {
            fixture.peer.onICEConnectivityChange?(.disconnected)
            try #require(fixture.controller.isNetworkUnstable)
        }

        _ = NSApplication.shared
        let defaults = MemoryDefaults()
        let windowRect = CGRect(x: 0, y: 0, width: 480, height: 300)
        let window = FocusedSessionTestWindow(contentRect: windowRect, controller: fixture.controller, defaults: defaults)
        defer { window.contentView = nil; window.close() }
        window.presentation.zoom = zoom
        window.installContent(
            SessionWindowContent(controller: fixture.controller, video: video, presentation: window.presentation,
                                 isApplicationActive: { true }, closeWindow: {}) {
                TestSessionVideoSurface()
            } permissions: { EmptyView() }
            .environment(\.displayScale, 1)
        )
        let hosting = try #require(window.contentView)
        if NSScreen.main != nil { window.center() }
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(CGSize(width: 480, height: 300))
        hosting.layoutSubtreeIfNeeded()
        // A standard window: the host's name in a real title bar with all three buttons.
        try #require(await waitFor(loopbackHangLimit) {
            window.title == (zoom == .fit ? "Mac mini · 网络不稳定" : "Mac mini")
        })
        #expect(window.titleVisibility == .visible)
        #expect(!window.titlebarAppearsTransparent)
        #expect(!window.styleMask.contains(.fullSizeContentView))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.collectionBehavior.contains(.fullScreenPrimary))
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let control = try #require(window.standardWindowButton(button))
            #expect(!control.isHiddenOrHasHiddenAncestor)
            #expect(control.isEnabled)
        }
        try #require(hosting.bounds.size == CGSize(width: 480, height: 300))
        #expect(hosting.bounds.size == window.contentLayoutRect.size)
        #expect(window.frame.height > hosting.bounds.height)
        let position: CGPoint
        let point: CGPoint
        let dragEnd: CGPoint
        let releasedPoint: CGPoint
        switch zoom {
        case .fit:
            position = CGPoint(x: 140, y: 75)
            point = CGPoint(x: 0.25, y: 0.75)
            dragEnd = CGPoint(x: 20, y: 150)
            releasedPoint = CGPoint(x: 0, y: 0.5)
        case .original:
            let scroll = try #require(findScrollView(in: hosting))
            let offset = CGPoint(x: 80, y: 120)
            scroll.contentView.scroll(to: offset)
            scroll.reflectScrolledClipView(scroll.contentView)
            try #require(scroll.documentVisibleRect.origin == offset)
            position = CGPoint(x: 120, y: 195)
            point = CGPoint(x: 0.25, y: 0.375)
            dragEnd = CGPoint(x: 197, y: 280)
            releasedPoint = CGPoint(x: 277.0 / 800, y: 140.0 / 600)
        }
        func send(_ type: NSEvent.EventType, at position: CGPoint, count: Int = 1, button: Int? = nil) throws {
            try sendMouse(type, to: window, at: position, count: count, button: button)
        }

        // The top of the picture is the host's: no toolbar handle covers it any more.
        let topEdge = CGPoint(x: 240, y: 288)
        let topPoint = zoom == .fit ? CGPoint(x: 0.5, y: 12.0 / 300) : CGPoint(x: 320.0 / 800, y: 132.0 / 600)
        try send(.leftMouseDown, at: topEdge)
        try send(.leftMouseUp, at: topEdge)
        var pictureClicksBeforeMainSequence: [InputMessage.Action] = [.down(.left, 1, topPoint), .up(.left, 1, topPoint)]
        #expect(fixture.peer.inputSent.map(\.action) == pictureClicksBeforeMainSequence)
        if zoom == .original {
            hosting.layoutSubtreeIfNeeded()
            // The「会话」menu's ⌃⌘C and ⌃⌘I stay with the controller.
            #expect(fixture.controller.clipboardSyncEnabled)
            try sendKey("c", code: 0x08, to: window)
            #expect(!fixture.controller.clipboardSyncEnabled)

            // This part of the picture is covered only while the statistics overlay is shown.
            let statisticsPosition = CGPoint(x: 398, y: 282)
            try send(.leftMouseDown, at: statisticsPosition)
            try send(.leftMouseUp, at: statisticsPosition)
            let statisticsPoint = CGPoint(x: 478.0 / 800, y: 138.0 / 600)
            pictureClicksBeforeMainSequence += [.down(.left, 1, statisticsPoint), .up(.left, 1, statisticsPoint)]
            #expect(fixture.peer.inputSent.map(\.action) == pictureClicksBeforeMainSequence)
            try sendKey("i", code: 0x22, to: window)
            #expect(window.presentation.showsStatistics)
            hosting.layoutSubtreeIfNeeded()
            try send(.leftMouseDown, at: statisticsPosition)
            try send(.leftMouseUp, at: statisticsPosition)
            #expect(fixture.peer.inputSent.map(\.action) == pictureClicksBeforeMainSequence)
        } else {
            // A black bar stays local.
            try send(.leftMouseDown, at: dragEnd)
            try send(.leftMouseUp, at: dragEnd)
            #expect(fixture.peer.inputSent.map(\.action) == pictureClicksBeforeMainSequence)
        }

        try send(.leftMouseDown, at: position)
        try send(.leftMouseUp, at: position)
        try send(.leftMouseDown, at: position, count: 2)
        try send(.leftMouseUp, at: position, count: 2)
        try send(.rightMouseDown, at: position)
        try send(.rightMouseUp, at: position)
        try send(.leftMouseDown, at: position)
        try send(.leftMouseDragged, at: position)
        try send(.leftMouseUp, at: dragEnd)
        try send(.otherMouseDown, at: position, button: 2)
        try send(.otherMouseUp, at: position, button: 2)
        try send(.otherMouseDown, at: position, button: 3)
        try send(.otherMouseDragged, at: position, button: 3)
        try send(.otherMouseUp, at: dragEnd, button: 3)
        try send(.otherMouseDown, at: position, button: 4)
        try send(.otherMouseUp, at: position, button: 4)
        // A sixth button stays local.
        try send(.otherMouseDown, at: position, button: 5)
        try send(.otherMouseUp, at: position, button: 5)
        #expect(fixture.peer.inputSent.map(\.action) == pictureClicksBeforeMainSequence + [
            .down(.left, 1, point), .up(.left, 1, point),
            .down(.left, 2, point), .up(.left, 2, point),
            .down(.right, 1, point), .up(.right, 1, point),
            .down(.left, 1, point), .move(point), .up(.left, 1, releasedPoint),
            .down(.middle, 1, point), .up(.middle, 1, point),
            .down(.back, 1, point), .move(point), .up(.back, 1, releasedPoint),
            .down(.forward, 1, point), .up(.forward, 1, point),
        ])
        if zoom == .fit {
            let inputCount = fixture.peer.inputSent.count
            clock.advance(to: 9)
            #expect(fixture.controller.isNetworkUnstable)
            fixture.peer.onICEConnectivityChange?(.restored)
            clock.advance(to: 10)
            await Task.yield()
            #expect(!fixture.controller.isNetworkUnstable)
            #expect(!fixture.peer.closed)
            try #require(await waitFor(loopbackHangLimit) { window.title == "Mac mini" })
            try send(.leftMouseDown, at: position)
            try send(.leftMouseUp, at: position)
            #expect(fixture.peer.inputSent.dropFirst(inputCount).map(\.action) == [
                .down(.left, 1, point), .up(.left, 1, point),
            ])
            try await checkFullScreenLayout(window, peer: fixture.peer)
        }

        let loggedClicks = String(decoding: try await log.snapshot(), as: UTF8.self).split(separator: "\n").filter {
            $0.contains("sendInput type=mouseDown ") || $0.contains("sendInput type=mouseUp ")
        }
        let forwardedClicks = fixture.peer.inputSent.filter { message in
            switch message.action {
            case .down, .up: true
            default: false
            }
        }
        #expect(loggedClicks.count == forwardedClicks.count)
        for (line, click) in zip(loggedClicks, forwardedClicks) {
            #expect(line.hasSuffix("sendInput type=\(click.typeName) eventID=\(click.eventID) accepted=true"))
        }
    }

    // A native Space needs a frontmost app on an unlocked console. When the
    // Mac mini locks after idling, loginwindow stays frontmost and AppKit
    // cannot enter full screen, so the test is skipped with that reason.
    nonisolated private static var consoleIsUnlocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["kCGSSessionOnConsoleKey"] as? Bool == true
            && session?["CGSSessionScreenIsLocked"] as? Bool != true
    }

    // The app's three event waits stop at 15 s each only to keep a lost AppKit
    // event from hanging (DKS-494), so this waits longer than all of them.
    @Test(.timeLimit(.minutes(2)),
          .enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1"),
          .enabled(if: ProcessInfo.processInfo.environment["CODEX_SANDBOX"] != "seatbelt",
                                          "Seatbelt provides AppKit windows without an NSScreen"),
          .enabled(if: consoleIsUnlocked, "A native full-screen Space needs an unlocked console session"))
    func sessionWindowEntersAndExitsNativeSpace() async throws {
        let products = Bundle(for: FocusedSessionTestWindow.self).bundleURL.deletingLastPathComponent()
        let directory = products.appending(path: "SessionWindowAppKitTest-\(UUID())")
        let application = directory.appending(path: "SessionWindowAppKitTest.app")
        let contents = application.appending(path: "Contents")
        let executables = contents.appending(path: "MacOS")
        let result = directory.appending(path: "result.txt")
        let files = FileManager.default
        try files.createDirectory(at: executables, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        try files.copyItem(at: products.appending(path: "SessionWindowAppKitTest"),
                           to: executables.appending(path: "SessionWindowAppKitTest"))
        try files.createSymbolicLink(at: executables.appending(path: "WebRTC.framework"),
                                     withDestinationURL: products.appending(path: "WebRTC.framework"))
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleExecutable": "SessionWindowAppKitTest",
            "CFBundleIdentifier": "com.dkeepersun.macdesktop.appkit-test",
            "CFBundleName": "SessionWindowAppKitTest",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
        ], format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        try await signAppKitTestBundle(application)

        // LaunchServices gives the test app ordinary window activation and its
        // own event loop. Waiting outside that loop leaves Swift Testing responsive.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.arguments = ["--test-result", result.path]
        let running = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
        defer { if !running.isTerminated { running.forceTerminate() } }
        let exited = try await waitFor(.seconds(75)) { running.isTerminated }
        let output = (try? String(contentsOf: result, encoding: .utf8)) ?? "The AppKit test app exited before writing a result."
        // The CI log keeps what the separate app verified, also on success.
        print(output)
        #expect(exited, "The AppKit test app was still running. \(output)")
        #expect(output.contains("SessionWindowAppKitTest: native Space entry and exit verified."), "\(output)")
    }

    private func signAppKitTestBundle(_ application: URL) async throws {
        // Binding the executable to its generated Info.plist requires a new
        // ad hoc seal. The temporary test app needs no signing identity.
        let signing = try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = ["--force", "--sign", "-", application.path]
            let diagnostics = Pipe()
            process.standardError = diagnostics
            try process.run()
            let output = String(decoding: diagnostics.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (succeeded: process.terminationReason == .exit && process.terminationStatus == 0, output: output)
        }.value
        try #require(signing.succeeded, "\(signing.output)")
    }

    /// DKS-595: a reconnect that ends, because the user cancelled it or its 60 seconds ran out after a long network
    /// loss, leaves the session window open with 「重新连接」 and 「关闭窗口」, like any other end (DKS-543). Only
    /// 「关闭窗口」 or the red button closes it.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aReconnectThatEndsKeepsTheSessionWindow(runsOut: Bool) async throws {
        let clock = ReconnectClock()
        let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
        defer { fixture.connection.finish() }
        try await fixture.startSession(openInput: true)
        _ = NSApplication.shared
        let window = FocusedSessionTestWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                              controller: fixture.controller)
        defer { window.contentView = nil; window.close() }
        var closeRequests = 0
        var returnedToList = 0
        window.onUserClose = { returnedToList += 1 }
        window.installContent(SessionWindowContent(controller: fixture.controller, video: WebRTCVideo(),
                                                   presentation: window.presentation, isApplicationActive: { true },
                                                   closeWindow: { closeRequests += 1 }) {
            TestSessionVideoSurface()
        } permissions: {
            EmptyView()
        })
        window.contentView?.layoutSubtreeIfNeeded()

        await fixture.peer.onPathChange?(.failed)
        try #require(fixture.controller.state == .reconnecting)
        window.contentView?.layoutSubtreeIfNeeded()
        await Task.yield()
        if runsOut {
            clock.advance(to: 60)
        } else {
            await fixture.controller.disconnect()
        }
        try #require(await waitFor(loopbackHangLimit) {
            window.contentView?.layoutSubtreeIfNeeded()
            return !fixture.controller.state.active
        })
        // Give the window time to react to the end, as it did when it still closed itself here.
        for _ in 0..<20 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!window.closed)
        #expect(closeRequests == 0)
        #expect(returnedToList == 0)
        let screen = try #require(fixture.controller.sessionEndScreen)
        #expect(screen.reconnect == .available)
        #expect(screen.defaultAction == .reconnect)
        #expect(screen.title == (runsOut ? "已断开（网络中断，重连超时）" : "你断开了会话"))
    }

    // AppKit delivers mouse events only to a window on screen.
    @Test(.timeLimit(.minutes(1)),
          .enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1"))
    func holdingOutsideThePictureEntersFullScreenAndDraggingMovesTheWindow() async throws {
        let fixture = try await ControllerFixture()
        defer { fixture.connection.finish() }
        _ = NSApplication.shared
        let window = FocusedSessionTestWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                              controller: fixture.controller)
        defer { window.contentView = nil; window.close() }
        var fullScreenRequests = 0
        var moves = 0
        window.onToggleFullScreen = { fullScreenRequests += 1 }
        window.onMoveWindow = { moves += 1 }
        window.installContent(ScrollView([.horizontal, .vertical]) {
            TestSessionVideoSurface().frame(width: 400, height: 300)
                .frame(width: 480, height: 300)
                .background { SessionWindowBackground() }
        })
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(CGSize(width: 480, height: 300))
        window.contentView?.layoutSubtreeIfNeeded()

        let blank = CGPoint(x: 20, y: 150)
        try sendMouse(.leftMouseDown, to: window, at: blank)
        try sendMouse(.leftMouseUp, to: window, at: blank)
        try await Task.sleep(for: .milliseconds(550))
        #expect(fullScreenRequests == 0)

        let moved = CGPoint(x: 25, y: 150)
        try sendMouse(.leftMouseDown, to: window, at: blank)
        try sendMouse(.leftMouseDragged, to: window, at: moved)
        try sendMouse(.leftMouseUp, to: window, at: moved)
        #expect(moves == 1)
        try await Task.sleep(for: .milliseconds(550))
        #expect(fullScreenRequests == 0)

        try sendMouse(.leftMouseDown, to: window, at: blank)
        try #require(await waitFor(loopbackHangLimit) { fullScreenRequests == 1 })
        try sendMouse(.leftMouseUp, to: window, at: blank)
    }

    private func openStandardWindow(_ fixture: ControllerFixture) -> FocusedSessionTestWindow {
        _ = NSApplication.shared
        let window = FocusedSessionTestWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                              controller: fixture.controller)
        window.installContent(SessionWindowContent(controller: fixture.controller, video: WebRTCVideo(),
                                                   presentation: window.presentation, isApplicationActive: { true },
                                                   closeWindow: {}) {
            TestSessionVideoSurface()
        } permissions: {
            EmptyView()
        })
        if NSScreen.main != nil { window.center() }
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @Test(.timeLimit(.minutes(1)))
    func redButtonEndsTheSessionAndReturnsToTheHostList() async throws {
        let clock = ReconnectClock()
        let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
        defer { fixture.connection.finish() }
        try await fixture.startSession(openInput: true)
        let window = openStandardWindow(fixture)
        defer { window.contentView = nil; window.close() }
        var returnedToHostList = 0
        window.onUserClose = { returnedToHostList += 1 }

        try #require(window.standardWindowButton(.closeButton)).performClick(nil)
        #expect(returnedToHostList == 1)
        #expect(window.closed)
        // Like「断开」: the host hears it over the input channel and the Go service, and nothing reconnects.
        #expect(fixture.peer.sessionEndsSent.count == 1)
        try #require(await waitFor(loopbackHangLimit) {
            fixture.connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
        })
        #expect(fixture.controller.state == .disconnected(.peerEnded))
        #expect(fixture.peer.closed)
        let sent = fixture.connection.sent.count
        clock.advance(to: 70)
        await Task.yield()
        #expect(fixture.connection.sent.count == sent)
        #expect(fixture.controller.state == .disconnected(.peerEnded))
        #expect(!fixture.controller.hasRestoredSessionWindowRequest)
    }

    @Test(.timeLimit(.minutes(1)))
    func yellowButtonMinimizesAndPausesThePictureUntilRestored() async throws {
        let clock = ReconnectClock()
        let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
        defer { fixture.connection.finish() }
        try await fixture.startSession(openInput: true)
        let window = openStandardWindow(fixture)
        defer { window.contentView = nil; window.close() }

        // Clicking the button for real leaves AppKit work behind that ends this process; its action is the same.
        let yellow = try #require(window.standardWindowButton(.miniaturizeButton))
        #expect(yellow.action == #selector(NSWindow.miniaturize(_:)))
        #expect(NSApp.sendAction(try #require(yellow.action), to: yellow.target, from: yellow))
        try #require(window.isMiniaturized)
        // DKS-267: a window that stays hidden for 0.5 s pauses the picture; the session goes on.
        #expect(!fixture.controller.isVideoPaused)
        clock.advance(to: 1)
        try #require(await waitFor(loopbackHangLimit) { fixture.controller.isVideoPaused })
        #expect(fixture.controller.state.active)

        window.deminiaturize(nil)
        #expect(!fixture.controller.isVideoPaused)
        #expect(fixture.controller.state.active)
        #expect(!fixture.connection.sent.contains(
            SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
        ))
        #expect(fixture.peer.sessionEndsSent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func fullScreenShortcutTogglesFullScreenWithoutReachingTheHost() async throws {
        let fixture = try await ControllerFixture()
        defer { fixture.connection.finish() }
        try await fixture.startSession(openInput: true)
        let window = openStandardWindow(fixture)
        defer { window.contentView = nil; window.close() }
        var fullScreenRequests = 0
        window.onToggleFullScreen = { fullScreenRequests += 1 }

        // The separate AppKit test app clicks the green button into a native Space and back:
        // a click here leaves AppKit work behind that ends the Swift Testing process.
        try sendKey("f", code: 0x03, to: window)
        #expect(fullScreenRequests == 1)
        #expect(fixture.controller.state.active)
        #expect(fixture.peer.inputSent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func capturedSessionMenuShortcutsStayWithTheController() async throws {
        let keyboard = FakeKeyboardTap()
        let fixture = try await ControllerFixture(keyboard: keyboard)
        defer { fixture.connection.finish() }
        try await fixture.startFocusedSession()
        try #require(fixture.controller.keyboardCaptureActive)
        let window = openStandardWindow(fixture)
        defer { window.contentView = nil; window.close() }
        var fullScreenRequests = 0
        window.onToggleFullScreen = { fullScreenRequests += 1 }

        func press(_ virtualKey: CGKeyCode) throws {
            for down in [true, false] {
                let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: down))
                event.flags = [.maskControl, .maskCommand]
                let input = try #require(QuartzKeyboardEventTap.keyEvent(for: event.type, event))
                #expect(keyboard.send(input))
            }
        }

        try press(0x22)  // ⌃⌘I
        #expect(window.presentation.showsStatistics)
        try press(0x08)  // ⌃⌘C
        #expect(!fixture.controller.clipboardSyncEnabled)
        try press(0x1F)  // ⌃⌘O
        #expect(window.presentation.zoom == .original)
        try press(0x03)  // ⌃⌘F
        #expect(fullScreenRequests == 1)
        #expect(fixture.peer.inputSent.isEmpty)
        // ⌃⌘T no longer belongs to a toolbar, so the host gets it.
        try press(0x11)
        #expect(fixture.peer.inputSent.map(\.action) == [.keyDown(PhysicalKey("KeyT")), .keyUp(PhysicalKey("KeyT"))])
    }

    @Test(.timeLimit(.minutes(1)))
    func capturedDisconnectShortcutEndsSessionAndConsumesTheKey() async throws {
        let keyboard = FakeKeyboardTap()
        let fixture = try await ControllerFixture(keyboard: keyboard)
        defer { fixture.connection.finish() }
        try await fixture.startFocusedSession()
        try #require(fixture.controller.keyboardCaptureActive)
        _ = NSApplication.shared
        let window = FocusedSessionTestWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                              controller: fixture.controller)
        defer { window.close() }

        func key(down: Bool, repeated: Bool = false, flags: CGEventFlags = [.maskControl, .maskCommand]) throws -> Bool {
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0x07, keyDown: down))
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
            let input = try #require(QuartzKeyboardEventTap.keyEvent(for: event.type, event))
            return keyboard.send(input)
        }

        let extraModifier: CGEventFlags = [.maskControl, .maskCommand, .maskShift]
        #expect(try key(down: true, flags: extraModifier))
        #expect(try key(down: false, flags: extraModifier))
        #expect(fixture.peer.inputSent.map(\.action) == [.keyDown(PhysicalKey("KeyX")), .keyUp(PhysicalKey("KeyX"))])
        let sentBeforeShortcut = fixture.peer.inputSent.count
        #expect(try key(down: true))
        #expect(try key(down: true, repeated: true))
        #expect(try key(down: false, flags: []))
        try #require(await waitFor(loopbackHangLimit) {
            fixture.connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
        })
        #expect(fixture.controller.state == .disconnected(.peerEnded))
        #expect(fixture.peer.inputSent.dropFirst(sentBeforeShortcut).allSatisfy { $0.action == .releaseAll })
    }
}

@MainActor private func sendMouse(
    _ type: NSEvent.EventType, to window: NSWindow, at position: CGPoint, count: Int = 1, button: Int? = nil
) throws {
    var event = try #require(NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: count, pressure: 1))
    if let button {
        // AppKit's factory cannot set the button number of an otherMouse event; Quartz can.
        let quartz = try #require(event.cgEvent)
        quartz.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event = try #require(NSEvent(cgEvent: quartz))
        try #require(event.buttonNumber == button && event.windowNumber == window.windowNumber
                     && event.locationInWindow == position)
    }
    window.sendEvent(event)
}

@MainActor private func sendKey(_ key: String, code: UInt16, to window: NSWindow) throws {
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, characters: key,
                                             charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    window.sendEvent(event)
}

@MainActor private func checkFullScreenLayout(_ window: FocusedSessionTestWindow, peer: AnswerPeer) async throws {
    // The separate AppKit test app verifies the native Space. This window
    // exercises the production layout and host input with a known display size.
    let originalFrame = window.frame
    let screenSize = CGSize(width: 1200, height: 768)
    window.keepsRequestedFrame = true
    window.presentation.zoom = .original
    window.presentation.showsStatistics = true
    window.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
    // Native full screen disables the resize border that intercepts edge clicks.
    window.styleMask.remove(.resizable)
    window.setContentSize(screenSize)
    #expect(!window.presentation.showsStatistics)
    let content = try #require(window.contentView)
    try #require(await waitFor(loopbackHangLimit) {
        content.layoutSubtreeIfNeeded()
        return findScrollView(in: content)?.bounds.size == screenSize
    })
    #expect(content.bounds.size == screenSize)

    // The test frame is 800 × 600. Points just inside its four corners must
    // reach the host, even for pixels next to an aspect-ratio black bar.
    let width = screenSize.width
    let height = screenSize.height
    let scale = min(width / 800, height / 600)
    let borderX = (width - 800 * scale) / 2
    let borderY = (height - 600 * scale) / 2
    if borderX > 0.5 || borderY > 0.5 {
        let blackBar = borderX > 0.5 ? CGPoint(x: borderX / 2, y: height / 2)
            : CGPoint(x: width / 2, y: borderY / 2)
        let previous = peer.inputSent.count
        try sendMouse(.leftMouseDown, to: window, at: blackBar)
        try sendMouse(.leftMouseUp, to: window, at: blackBar)
        #expect(peer.inputSent.count == previous)
    }
    let left = borderX + 1
    let right = width - borderX - 1
    let bottom = borderY + 1
    let top = height - borderY - 1
    let corners = [CGPoint(x: left, y: top), CGPoint(x: right, y: top),
                   CGPoint(x: left, y: bottom), CGPoint(x: right, y: bottom)]
    let expected = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)]
    for (position, corner) in zip(corners, expected) {
        let previous = peer.inputSent.count
        try sendMouse(.leftMouseDown, to: window, at: position)
        try sendMouse(.leftMouseUp, to: window, at: position)
        let input = peer.inputSent.dropFirst(previous).map(\.action)
        try #require(input.count == 2, "Click did not reach the host at \(position)")
        guard case let .down(.left, 1, actual) = input[0] else {
            Issue.record("Expected a press at \(position)")
            continue
        }
        #expect(abs(actual.x - corner.x) * 800 * scale <= 2)
        #expect(abs(actual.y - corner.y) * 600 * scale <= 2)
        #expect(input[1] == .up(.left, 1, actual))
    }
    window.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
    window.styleMask.insert(.resizable)
    window.setFrame(originalFrame, display: false)
    #expect(window.presentation.effectiveZoom == .original)
}

@MainActor private func findScrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView { return scroll }
    return view.subviews.lazy.compactMap(findScrollView(in:)).first
}

@Test(.timeLimit(.minutes(1))) @MainActor func mouseButtonDropsLogOncePerConsecutiveReason() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    fixture.peer.clipboardChannel.open()

    var loggedReasons: [String] = []
    var aspectRatio: CGFloat?
    let mouse = SessionMouseInput(controller: fixture.controller, frameAspectRatio: { aspectRatio }) {
        loggedReasons.append($0)
    }
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 200)
    let inside = CGPoint(x: 100, y: 100)
    let blackBar = CGPoint(x: 100, y: 25)

    func click(at point: CGPoint = CGPoint(x: 100, y: 100), focus: SessionMouseInput.Focus = .focused,
               local: Bool = false) {
        mouse.forward(.down(.left, 1), at: point, in: bounds, focus: focus, blocksForwarding: local)
        mouse.forward(.up(.left, 1), at: point, in: bounds, focus: focus, blocksForwarding: local)
    }

    click()
    click()
    aspectRatio = 2
    click(focus: .windowNotKey)
    click(focus: .applicationInactive)
    click(local: true)
    mouse.forward(.move, at: inside, in: bounds, focus: .focused, blocksForwarding: true)
    click(local: true)
    click(at: blackBar)
    try #require(fixture.controller.beginFileDrag())
    click()
    click()
    fixture.controller.cancelFileDrag()
    #expect(fixture.peer.inputSent.isEmpty)

    click(local: true)
    click()
    click(local: true)

    let visibleRect = CGRect(x: 0, y: 0, width: 80, height: 200)
    mouse.observeClick(.down(.right, 1), at: inside, in: bounds, focus: .focused,
                       blocksForwarding: false, visibleRect: visibleRect)
    mouse.observeClick(.up(.right, 1), at: inside, in: bounds, focus: .focused,
                       blocksForwarding: false, visibleRect: visibleRect)
    #expect(fixture.peer.inputSent.count == 2)

    mouse.forward(.down(.left, 1), at: inside, in: bounds, focus: .focused)
    mouse.observeClick(.up(.left, 1), at: blackBar, in: bounds, focus: .focused,
                       blocksForwarding: true, visibleRect: visibleRect)
    mouse.forward(.up(.left, 1), at: blackBar, in: bounds, focus: .focused, blocksForwarding: true)
    #expect(fixture.peer.inputSent.count == 4)
    #expect(loggedReasons == [
        "noPicture", "windowNotKey", "applicationInactive", "localControl", "outsidePicture",
        "fileDrag", "localControl", "localControl", "outsidePicture",
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func accountRequiredWaitsForASignInOrAnExplicitRetry(usesOverride: Bool) async throws {
    let defaults = MemoryDefaults()
    let builtInAddress = "https://remote.example:9443"
    let developmentAddress = "http://127.0.0.1:8080"
    if usesOverride { defaults.set(developmentAddress, forKey: "serverAddress") }
    let address = ServerAddress.resolve(defaults: defaults, builtInAddress: builtInAddress)
    let expectedAddress = usesOverride ? developmentAddress : builtInAddress

    let rejected = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    var attempts = 0
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { address in
            #expect(address == expectedAddress)
            attempts += 1
            return attempts == 1 ? rejected : restored
        }
    )
    defer {
        rejected.finish()
        restored.finish()
    }

    controller.connect(to: address)
    try await rejected.waitForRegistration()
    #expect(rejected.sent == [ControllerSignaling.registration(name: "MacBook", installationID: "install-1")])
    rejected.finish(throwing: .accountRequired)
    while !rejected.ended { try await Task.sleep(for: .milliseconds(1)) }

    #expect(controller.serverStatus == .failed(.accountRequired))
    #expect(controller.hosts.isEmpty)
    controller.connect(to: address)
    try await Task.sleep(for: .milliseconds(50))
    try #require(attempts == 1)

    // Saving the settings tries again.
    controller.connect(to: address, retryRejectedRegistration: true)
    try await restored.waitForRegistration()
    #expect(controller.serverStatus == .reconnecting)
    #expect(attempts == 2)
    #expect(restored.sent == [ControllerSignaling.registration(name: "MacBook", installationID: "install-1")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostActivityRecordsObservedPresenceAndEstablishedSessionsAcrossLaunches() async throws {
    let defaults = MemoryDefaults()
    let connection = FakeSignalingConnection()
    let peer = AnswerPeer()
    let seenAt = Date(timeIntervalSince1970: 1_000)
    let connectedAt = seenAt.addingTimeInterval(60)
    let wentOfflineAt = seenAt.addingTimeInterval(5 * 60)
    var date = seenAt
    func makeController() -> ControllerSessionEngine {
        ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
            makeConnection: { _ in connection }, hostHistoryDefaults: defaults, wallClock: { date }
        )
    }
    let controller = makeController()
    let online = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let offline = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    defer { connection.finish() }
    #expect(controller.hostActivity(for: offline).statusLabel(online: false, at: date) == "离线 · 未记录上次在线")

    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([online])))
    #expect(controller.hostActivity(for: online).lastSeenOnline == seenAt)
    #expect(controller.hostActivity(for: online).statusLabel(online: true, at: date) == "在线")
    try #require(await controller.requestSession(with: online))
    #expect(controller.hostActivity(for: online).lastConnected == nil)
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    date = connectedAt
    peer.onInput?(.opened)
    #expect(controller.hostActivity(for: online).lastConnected == connectedAt)
    date = wentOfflineAt
    controller.setSessionPictureReady(true)
    await controller.disconnect()
    try await connection.deliver(SignalingMessage(.deviceList([offline])))
    date = wentOfflineAt.addingTimeInterval(5 * 60)
    try await connection.deliver(SignalingMessage(.deviceList([offline])))
    let activity = makeController().hostActivity(for: offline)
    #expect(activity.lastSeenOnline == wentOfflineAt)
    #expect(activity.statusLabel(online: false, at: date) == "离线 · 上次在线 5 分钟前")
    #expect(activity.lastConnected == connectedAt)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func reopeningShowsTheLastOnlineObservation(afterSignalingLoss: Bool) async throws {
    let defaults = MemoryDefaults()
    let first = FakeSignalingConnection()
    let reopened = FakeSignalingConnection()
    let clock = ReconnectClock()
    let listedAt = Date(timeIntervalSince1970: 1_000)
    var date = listedAt
    func makeController(connection: FakeSignalingConnection) -> ControllerSessionEngine {
        ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
            makeConnection: { _ in connection }, now: { clock.now }, sleepUntil: clock.sleep,
            hostHistoryDefaults: defaults, wallClock: { date }
        )
    }
    defer {
        first.finish()
        reopened.finish()
    }
    let online = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let offline = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    let controller = makeController(connection: first)
    controller.connect(to: "server")
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([online])))

    let lastObservedAt = listedAt.addingTimeInterval(2 * 60 * 60)
    date = lastObservedAt
    if afterSignalingLoss {
        first.finish()
        try #require(await waitFor(loopbackHangLimit) { controller.hosts.isEmpty })
        date = lastObservedAt.addingTimeInterval(60)
    }
    _ = await controller.shutdown(afterLastWindowClosed: false)

    date = lastObservedAt.addingTimeInterval(5 * 60)
    let newController = makeController(connection: reopened)
    newController.connect(to: "server")
    try await reopened.waitForRegistration()
    try await reopened.deliver(SignalingMessage(.deviceList([offline])))
    let host = try #require(newController.hosts.first)
    let activity = newController.hostActivity(for: host)
    #expect(activity.lastSeenOnline == lastObservedAt)
    #expect(activity.statusLabel(online: host.online, at: date) == "离线 · 上次在线 5 分钟前")

    date = lastObservedAt.addingTimeInterval(86_399)
    #expect(activity.statusLabel(online: host.online, at: date) == "离线 · 上次在线 23 小时前")
    date = lastObservedAt.addingTimeInterval(86_400)
    #expect(activity.statusLabel(online: host.online, at: date) == "离线 · 上次在线 1 天前")
    date = lastObservedAt.addingTimeInterval(3 * 86_400)
    #expect(activity.statusLabel(online: host.online, at: date) == "离线 · 上次在线 3 天前")
}

@MainActor private final class FakeSignalingConnection: SignalingConnection {
    private struct Delivery {
        let message: SignalingMessage
        let completion: CheckedContinuation<Void, any Error>
    }

    private let incoming = AsyncStream.makeStream(of: Delivery.self)
    private let registered = AsyncStream.makeStream(of: Void.self)
    private var exit: (any Error)?
    private(set) var sent: [SignalingMessage] = []
    private(set) var ended = false
    private(set) var aborted = false
    let answers = AsyncStream.makeStream(of: SignalingMessage.self)
    var forward: SendSignalingMessage?
    var onClose: (() -> Void)?
    var waitForCloseReply: (() async -> Void)?

    private let upgradesWebSocket: Bool
    private let onRun: @MainActor () -> Void

    init(upgradesWebSocket: Bool = true, onRun: @escaping @MainActor () -> Void = {}) {
        self.upgradesWebSocket = upgradesWebSocket
        self.onRun = onRun
    }

    func send(_ message: SignalingMessage) async throws {
        try Task.checkCancellation()
        sent.append(message)
        if message.kind == .answer { answers.continuation.yield(message) }
        try await forward?(message)
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async {
        if let finalMessage { try? await send(finalMessage) }
        onClose?()
        finish()
        await waitForCloseReply?()
    }

    func abort() {
        aborted = true
        finish()
    }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        onRun()
        defer {
            ended = true
            registered.continuation.finish()
        }
        if upgradesWebSocket {
            try await register()
            registered.continuation.yield()
        }
        for await delivery in incoming.stream {
            do {
                try await receive(delivery.message)
                delivery.completion.resume()
            } catch {
                delivery.completion.resume(throwing: error)
                throw error
            }
        }
        if let exit { throw exit }
    }

    var requestedHosts: [String] {
        sent.compactMap { message in
            guard case let .sessionRequest(hostID, _) = message.payload else { return nil }
            return hostID
        }
    }

    func waitForRegistration() async throws {
        var registrations = registered.stream.makeAsyncIterator()
        let registration: Void? = await registrations.next()
        try #require(registration != nil)
    }

    func deliver(_ message: SignalingMessage) async throws {
        try await withCheckedThrowingContinuation { completion in
            let result = incoming.continuation.yield(Delivery(message: message, completion: completion))
            if case .terminated = result {
                completion.resume(throwing: CancellationError())
            }
        }
    }

    func finish(throwing exit: SignalingExit) {
        finish(throwing: exit as any Error)
    }

    func finish(throwing exit: (any Error)? = nil) {
        self.exit = exit
        incoming.continuation.finish()
    }
}

@MainActor private struct ControllerFixture {
    let connection = FakeSignalingConnection()
    let peer = AnswerPeer()
    let controller: ControllerSessionEngine
    let host: Device

    init(
        keyboard: (any KeyboardEventTap)? = nil, access: any ControllerPermissionAccess = FakeControllerPermissionAccess(),
        keyboardCapturePreferred: Bool = true, saveKeyboardCapturePreference: @escaping (Bool) -> Void = { _ in },
        now: @escaping () -> ContinuousClock.Instant = { .now }, savedHostID: String? = nil,
        resumeHostID: String? = nil,
        sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        },
        hostOnline: Bool = true,
        renderIntervalSeconds: @escaping @MainActor () -> Double? = { nil },
        logVideoDiagnostics: (@MainActor (String) -> Void)? = nil,
        logSessionReconnect: (@MainActor (String) -> Void)? = nil,
        diagnosticDebugLog: RollingDebugLog? = nil,
        clipboard: (any Clipboard)? = nil, fileTransfers: FileTransferConfiguration? = nil,
        transferSleep: @escaping TransferSleep = { try await Task.sleep(for: $0) },
        clipboardSyncEnabled: Bool = true, saveClipboardSyncPreference: @escaping (Bool) -> Void = { _ in }
    ) async throws {
        host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: hostOnline)
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer },
            access: access,
            makeConnection: { [connection] _ in connection }, keyboard: keyboard ?? FakeKeyboardTap(),
            keyboardCapturePreferred: keyboardCapturePreferred,
            saveKeyboardCapturePreference: saveKeyboardCapturePreference, now: now,
            sleepUntil: sleepUntil, savedHostID: savedHostID, resumeHostID: resumeHostID,
            renderIntervalSeconds: renderIntervalSeconds, logVideoDiagnostics: logVideoDiagnostics,
            logSessionReconnect: logSessionReconnect, diagnosticDebugLog: diagnosticDebugLog,
            clipboard: clipboard, fileTransfers: fileTransfers, transferSleep: transferSleep,
            clipboardSyncEnabled: clipboardSyncEnabled, saveClipboardSyncPreference: saveClipboardSyncPreference
        )
        controller.connect(to: "server")
        try await connection.waitForRegistration()
        try await connection.deliver(SignalingMessage(.deviceList([host])))
    }

    func startSession(openInput: Bool = false, hasPointer: Bool = false) async throws {
        try #require(await controller.requestSession(with: host))
        try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
        if openInput { peer.onInput?(.opened) }
        peer.isPointerChannelOpen = hasPointer
    }

    func startFocusedSession(hasPointer: Bool = false) async throws {
        try await startSession(hasPointer: hasPointer)
        controller.setSessionWindowFocused(true)
        controller.setSessionPictureReady(true)
        peer.onInput?(.opened)
    }
}

private func echo(for input: InputMessage) -> InputMessage {
    InputMessage(input.eventID, .echo)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func sessionShortcutsSendPairedInputRegardlessOfKeyboardCapture(capturesKeyboard: Bool) async throws {
    let fixture = try await ControllerFixture(keyboardCapturePreferred: capturesKeyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    #expect(controller.keyboardCaptureActive == capturesKeyboard)
    let chords: [(SessionShortcut, [PhysicalKey])] = [
        (.appSwitcher, ["MetaLeft", "Tab"]),
        (.spotlight, ["MetaLeft", "Space"]),
        (.inputSource, ["ControlLeft", "Space"]),
        (.forceQuit, ["MetaLeft", "AltLeft", "Escape"]),
        (.lockScreen, ["ControlLeft", "MetaLeft", "KeyQ"]),
        (.captureScreen, ["MetaLeft", "ShiftLeft", "Digit3"]),
        (.captureSelection, ["MetaLeft", "ShiftLeft", "Digit4"]),
    ]
    #expect(Set(SessionShortcut.allCases) == Set(chords.map(\.0)))
    var expected: [InputMessage.Action] = []
    for (shortcut, keys) in chords {
        controller.sendShortcut(shortcut)
        expected.append(contentsOf: keys.map { .keyDown($0) })
        expected.append(contentsOf: keys.reversed().map { .keyUp($0) })
    }
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
    #expect(fixture.peer.pointerSent.isEmpty)
    #expect(controller.keyboardCaptureActive == capturesKeyboard)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func appSwitcherReleasesCommandBeforeRestoringThePhysicallyHeldKeys(
    holdsRightCommand: Bool, backedUp: Bool
) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    #expect(keyboard.key("MetaLeft"))
    if holdsRightCommand { #expect(keyboard.key("MetaRight")) }
    fixture.peer.acceptInput = !backedUp

    fixture.controller.sendShortcut(.appSwitcher)
    let heldKeyCount = holdsRightCommand ? 2 : 1
    if backedUp { #expect(fixture.peer.inputSent.count == heldKeyCount) }
    if holdsRightCommand { #expect(keyboard.key("MetaRight", down: false)) }
    #expect(keyboard.key("MetaLeft", down: false))
    fixture.peer.acceptInput = true
    fixture.controller.displayFrame()

    let chord: [InputMessage.Action] = [
        .keyDown("MetaLeft"), .keyDown("Tab"), .keyUp("Tab"), .keyUp("MetaLeft"),
    ]
    let expected: [InputMessage.Action] = holdsRightCommand ? [
        .keyDown("MetaLeft"), .keyDown("MetaRight"),
        .keyUp("MetaLeft"), .keyUp("MetaRight"),
    ] + chord + [
        .keyDown("MetaRight"), .keyDown("MetaLeft"),
        .keyUp("MetaRight"), .keyUp("MetaLeft"),
    ] : [.keyDown("MetaLeft"), .keyUp("MetaLeft")] + chord + [.keyDown("MetaLeft"), .keyUp("MetaLeft")]
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionShortcutRestoresHeldModifiersAfterTheChord() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    #expect(keyboard.key("ControlLeft"))
    #expect(keyboard.key("AltLeft"))

    fixture.controller.sendShortcut(.inputSource)
    #expect(keyboard.key("AltLeft", down: false))
    #expect(keyboard.key("ControlLeft", down: false))

    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("ControlLeft"), .keyDown("AltLeft"),
        .keyUp("AltLeft"), .keyUp("ControlLeft"),
        .keyDown("ControlLeft"), .keyDown("Space"), .keyUp("Space"), .keyUp("ControlLeft"),
        .keyDown("ControlLeft"), .keyDown("AltLeft"),
        .keyUp("AltLeft"), .keyUp("ControlLeft"),
    ])

    #expect(fixture.controller.canSendShortcut(.inputSource))
    #expect(keyboard.key("Space"))
    #expect(!fixture.controller.canSendShortcut(.inputSource))
    #expect(keyboard.key("Space", down: false))
    #expect(fixture.controller.canSendShortcut(.inputSource))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hoverUsesPointerOnlyWhileItIsOpen() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let first = CGPoint(x: 0.25, y: 0.25)
    let middle = CGPoint(x: 0.5, y: 0.5)
    let last = CGPoint(x: 0.75, y: 0.75)

    controller.mouse(.move, at: first, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.inputSent == [InputMessage(1, .move(first))])
    #expect(fixture.peer.pointerSent.isEmpty)

    fixture.peer.isPointerChannelOpen = true
    controller.mouse(.move, at: first, in: picture)
    controller.mouse(.move, at: middle, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.pointerSent == [InputMessage(1, hoverAt: middle, modifierFlags: [])])
    #expect(fixture.peer.inputSent.count == 1)

    fixture.peer.acceptPointer = false
    controller.mouse(.move, at: last, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.inputSent.count == 1)
    #expect(fixture.peer.pointerSent.count == 1)
    fixture.peer.isPointerChannelOpen = false
    controller.displayFrame()
    #expect(fixture.peer.inputSent == [InputMessage(1, .move(first)), InputMessage(2, .move(last))])

    await controller.disconnect()
    #expect(fixture.peer.closed)
    #expect(fixture.peer.onInput == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hoverFallsBackToInputWhenTheHostCannotCreatePointer() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()

    let hostPeer = BufferedHostPeer { frame in
        if let message = try? JSONDecoder().decode(InputMessage.self, from: frame) {
            fixture.peer.onInput?(.message(message))
        }
    }
    hostPeer.rejectPointerCreation = true
    var sent: [SignalingMessage] = []
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: {
        posted.append($0)
        return true
    }, makePeer: { _, _ in hostPeer }, send: { message in
        sent.append(message)
        try await fixture.connection.deliver(message)
    })
    fixture.connection.forward = { [weak host] message in try await host?.receive(message) }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try #require(sent == [SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer"))])
    try #require(hostPeer.channelLabels.contains(SessionDataChannelLabel.input.rawValue))
    fixture.peer.isPointerChannelOpen = hostPeer.channelLabels.contains(SessionDataChannelLabel.pointer.rawValue)
    let receiveInput = try #require(hostPeer.onInput)
    fixture.peer.forwardInput = { receiveInput(.message($0)) }
    await hostPeer.onPathChange?(.direct)
    await fixture.peer.onPathChange?(.direct)
    receiveInput(.opened)
    fixture.peer.onInput?(.opened)
    #expect(host.state == .direct)
    #expect(fixture.controller.state == .direct)

    let point = CGPoint(x: 0.5, y: 0.5)
    fixture.controller.mouse(.move, at: point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    fixture.controller.displayFrame()
    #expect(fixture.peer.pointerSent.isEmpty)
    #expect(fixture.peer.inputSent == [InputMessage(1, .move(point))])
    try #require(try await waitFor(loopbackHangLimit) { fixture.controller.inputEchoRTT != nil })
    #expect(posted == [PostedMouseEvent(kind: .move, point: CGPoint(x: 400, y: 225))])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func dragAndModifierTransitionsUseReliableInputInOrder() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let middle = CGPoint(x: 0.5, y: 0.5)
    let end = CGPoint(x: 0.75, y: 0.75)

    #expect(keyboard.key("ShiftLeft"))
    controller.mouse(.down(.left, 1), at: start, in: picture)
    controller.mouse(.down(.right, 1), at: start, in: picture)
    controller.mouse(.move, at: middle, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    controller.mouse(.up(.right, 1), at: middle, in: picture)
    controller.mouse(.move, at: end, in: picture)
    controller.displayFrame()
    controller.mouse(.up(.left, 1), at: end, in: picture)
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("ShiftLeft"), .down(.left, 1, start), .down(.right, 1, start), .move(middle),
        .keyUp("ShiftLeft"), .up(.right, 1, middle), .move(end), .up(.left, 1, end),
    ])
    #expect(fixture.peer.inputSent.allSatisfy { $0.modifierFlags == nil })
    #expect(fixture.peer.pointerSent.isEmpty)

    controller.mouse(.move, at: start, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.pointerSent == [InputMessage(1, hoverAt: start, modifierFlags: [])])
}

@Test(.timeLimit(.minutes(1))) @MainActor func physicalDragStaysReliableWhenCancellationClearsForwardedButtons() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let end = CGPoint(x: 0.5, y: 0.5)
    controller.mouse(.down(.left, 1), at: .zero, in: picture)
    fixture.peer.acceptInput = false
    #expect(keyboard.key("KeyA"))
    try #require(try await waitFor(loopbackHangLimit) {
        fixture.peer.inputAttempts.contains { $0.action == .releaseAll }
    })

    controller.mouse(.drag, at: end, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.pointerSent.isEmpty)
    fixture.peer.acceptInput = true
    try #require(await fixture.peer.waitForInput(.releaseAll) != nil)
    controller.displayFrame()
    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, .zero), .releaseAll, .move(end)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hoverKeepsItsModifiersWhileReliableInputIsBlocked() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)

    let hostPeer = BufferedHostPeer { _ in }
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: {
        posted.append($0)
        return true
    }, injectKey: { _ in true }, makePeer: { _, _ in hostPeer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let receiveHover = try #require(hostPeer.onPointer)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)

    fixture.peer.acceptInput = false
    #expect(keyboard.key("ShiftLeft"))
    controller.mouse(.move, at: CGPoint(x: 0.25, y: 0.5), in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    controller.displayFrame()
    let firstHover = try #require(fixture.peer.pointerSent.last)
    let packet = try JSONEncoder().encode(firstHover)
    receiveHover(.message(try JSONDecoder().decode(InputMessage.self, from: packet)))
    #expect(posted.map(\.point) == [CGPoint(x: 200, y: 225)])
    #expect(posted.last?.flags.contains(.maskShift) == true)

    controller.mouse(.move, at: CGPoint(x: 0.5, y: 0.5), in: picture)
    try #require(try await waitFor(loopbackHangLimit) {
        fixture.peer.inputAttempts.contains { $0.action == .releaseAll }
    })
    controller.displayFrame()
    receiveHover(.message(try #require(fixture.peer.pointerSent.last)))
    #expect(fixture.peer.inputSent.isEmpty)
    #expect(posted.map(\.kind) == [.move, .move])
    #expect(posted.last?.point == CGPoint(x: 400, y: 225))
    #expect(posted.last?.flags.isEmpty == true)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func lostHoverDoesNotAffectReliableInputEcho() async throws {
    let now = ContinuousClock.now
    let keyboard = FakeKeyboardTap()
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let controllerLog = RollingDebugLog(directory: directory.appending(path: "controller"))
    let hostLog = RollingDebugLog(directory: directory.appending(path: "host"))
    let fixture = try await ControllerFixture(keyboard: keyboard, now: { now }, diagnosticDebugLog: controllerLog)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)

    var echoed: [InputMessage] = []
    let hostPeer = BufferedHostPeer { frame in
        guard let reply = try? JSONDecoder().decode(InputMessage.self, from: frame) else { return }
        echoed.append(reply)
        fixture.peer.onInput?(.message(reply))
    }
    var pressedKeys: [String] = []
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: {
            posted.append($0)
            return true
        }, injectKey: {
            if $0.isDown { pressedKeys.append($0.code) }
            return true
        }, diagnosticDebugLog: hostLog, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let receiveInput = try #require(hostPeer.onInput)

    #expect(keyboard.key("KeyA"))
    let key = try #require(fixture.peer.inputSent.last)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    // Withhold every pointer packet and delay the first reliable packet's delivery.
    for _ in 0..<1_025 {
        fixture.controller.mouse(.move, at: .zero, in: picture)
        fixture.controller.displayFrame()
    }
    #expect(fixture.peer.pointerSent.count == 1_025)
    #expect(fixture.peer.inputSent == [key])
    receiveInput(.message(key))
    try #require(try await waitFor(loopbackHangLimit) { echoed == [echo(for: key)] })
    #expect(fixture.controller.inputEchoRTT?.average == .zero)

    fixture.peer.forwardInput = { receiveInput(.message($0)) }
    #expect(keyboard.key("KeyB"))
    let click = CGPoint(x: 0.5, y: 0.5)
    fixture.controller.mouse(.down(.left, 1), at: click, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: click, in: picture)
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("KeyA"), .keyDown("KeyB"), .down(.left, 1, click), .up(.left, 1, click),
    ])
    try #require(try await waitFor(loopbackHangLimit) { echoed.count == 4 })
    #expect(echoed == fixture.peer.inputSent.map(echo(for:)))
    #expect(pressedKeys == ["KeyA", "KeyB"])
    let clickLocation = CGPoint(x: 400, y: 225)
    #expect(posted == [
        PostedMouseEvent(kind: .down(.left), point: clickLocation, clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: clickLocation, clickCount: 1),
    ])
    let hostMessages = String(decoding: try await hostLog.snapshot(), as: UTF8.self)
    let controllerMessages = String(decoding: try await controllerLog.snapshot(), as: UTF8.self)
    #expect(hostMessages.contains("Received type=mouseDown eventID=3"))
    #expect(hostMessages.contains("Injection result eventID=3 outcome=executed"))
    #expect(controllerMessages.contains("sendInput type=mouseDown eventID=3 accepted=true"))
    #expect(controllerMessages.contains("Received inputEcho eventID=3"))
    #expect(!hostMessages.contains("KeyB"))
    #expect(!controllerMessages.contains("KeyB"))
    await host.close()
}

@Test @MainActor func clicksFollowThePictureWhenEnteringAndLeavingFullScreen() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let windowed = CGSize(width: 960, height: 720)
    let fullScreen = CGSize(width: 1920, height: 900)
    let position = CGPoint(x: 240, y: 225)
    let layouts: [(viewport: CGSize, blackBar: CGPoint, normalized: CGPoint)] = [
        (windowed, CGPoint(x: 240, y: 0), CGPoint(x: 0.25, y: 0.25)),
        (fullScreen, CGPoint(x: 0, y: 225), CGPoint(x: 0.05, y: 0.25)),
        (windowed, CGPoint(x: 240, y: 0), CGPoint(x: 0.25, y: 0.25)),
    ]

    for (viewport, blackBar, normalized) in layouts {
        let picture = ControllerSessionEngine.pictureRect(in: viewport, aspectRatio: 16.0 / 9.0)
        let sentBeforeClick = fixture.peer.inputSent.count
        fixture.controller.mouse(.down(.left, 1), at: blackBar, in: picture)
        #expect(fixture.peer.inputSent.count == sentBeforeClick)

        fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
        fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
        #expect(fixture.peer.inputSent.dropFirst(sentBeforeClick).map(\.action) == [
            .down(.left, 1, normalized), .up(.left, 1, normalized),
        ])
        #expect(fixture.controller.keyboardCaptureActive)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTUsesSuccessfulSendsAndExpiresOldSamples() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)

    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    now = now.advanced(by: .seconds(1))
    fixture.peer.onInput?(.opened)
    let down = try #require(fixture.peer.inputSent.last)
    #expect(fixture.controller.inputEchoRTT == nil)
    now = now.advanced(by: .milliseconds(20))
    fixture.peer.onInput?(.message(InputMessage(down.eventID, .echo)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))

    now = now.advanced(by: .seconds(1))
    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    let up = try #require(fixture.peer.inputSent.last)
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.controller.displayFrame()
    now = now.advanced(by: .milliseconds(40))
    fixture.peer.onInput?(.message(echo(for: down)))
    fixture.peer.onInput?(.message(InputMessage(up.eventID, .echo)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(30))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(40))

    now = now.advanced(by: .milliseconds(4_001))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(40))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(40))
    now = now.advanced(by: .seconds(1))
    #expect(fixture.controller.inputEchoRTT == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTIncludesDelayedMouseUpAfterNewerEcho() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let receive = try #require(fixture.peer.onInput)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)

    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    let delayedUp = try #require(fixture.peer.inputSent.last)
    now = now.advanced(by: .milliseconds(100))
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.controller.displayFrame()
    let move = try #require(fixture.peer.inputSent.last)

    now = now.advanced(by: .milliseconds(20))
    receive(.message(echo(for: move)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))
    now = now.advanced(by: .milliseconds(280))
    receive(.message(echo(for: delayedUp)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(210))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(400))

    now = now.advanced(by: .milliseconds(50))
    receive(.message(echo(for: delayedUp)))
    receive(.message(echo(for: move)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(210))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(400))
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTExpiresPendingInputAfterTenSeconds() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    let down = try #require(fixture.peer.inputSent.last)
    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    let expiredUp = try #require(fixture.peer.inputSent.last)

    now = now.advanced(by: .milliseconds(1))
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    fixture.controller.mouse(.up(.right, 1), at: position, in: picture)
    let up = try #require(fixture.peer.inputSent.last)

    now = now.advanced(by: .seconds(10))
    fixture.peer.onInput?(.message(echo(for: down)))
    #expect(fixture.controller.inputEchoRTT == nil)
    fixture.peer.onInput?(.message(echo(for: up)))
    fixture.peer.onInput?(.message(echo(for: expiredUp)))
    #expect(fixture.controller.inputEchoRTT?.average == .seconds(10))
    #expect(fixture.controller.inputEchoRTT?.maximum == .seconds(10))
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTClearsWhenInputChannelClosesAndRestarts() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let receive = try #require(fixture.peer.onInput)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    let down = try #require(fixture.peer.inputSent.last)
    receive(.message(echo(for: down)))
    try #require(fixture.controller.inputEchoRTT != nil)
    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    let up = try #require(fixture.peer.inputSent.last)

    receive(.closed)
    receive(.message(echo(for: up)))
    #expect(fixture.controller.inputEchoRTT == nil)

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    let receiveNext = try #require(fixture.peer.onInput)
    receiveNext(.opened)
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    let nextDown = try #require(fixture.peer.inputSent.last)
    now = now.advanced(by: .milliseconds(20))
    receive(.message(echo(for: nextDown)))
    receiveNext(.message(echo(for: up)))
    #expect(fixture.controller.inputEchoRTT == nil)
    receiveNext(.message(echo(for: nextDown)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTRecoversAfterEvictionAndSkippedEchoes() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)

    // Send beyond the 1,024-entry limit before any send can expire.
    for _ in 0..<1_025 {
        fixture.controller.mouse(.move, at: position, in: picture)
        fixture.controller.displayFrame()
        now = now.advanced(by: .milliseconds(4))
    }
    try #require(fixture.peer.inputSent.count == 1_025)
    let evicted = fixture.peer.inputSent[0]
    let oldest = fixture.peer.inputSent[1]
    let skipped = fixture.peer.inputSent[2]
    let newest = try #require(fixture.peer.inputSent.last)
    fixture.peer.onInput?(.message(echo(for: evicted)))
    #expect(fixture.controller.inputEchoRTT == nil)
    fixture.peer.onInput?(.message(echo(for: oldest)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(4_096))

    now = now.advanced(by: .milliseconds(4))
    fixture.peer.onInput?(.message(echo(for: newest)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(2_052))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(4_096))
    now = now.advanced(by: .milliseconds(4))
    fixture.peer.onInput?(.message(echo(for: newest)))
    fixture.peer.onInput?(.message(echo(for: skipped)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(2_052))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(4_096))
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func unexecutedInputDoesNotUsePendingCapacityOrContributeRTT(synchronous: Bool) async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let receive = try #require(fixture.peer.onInput)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    let pendingSuccess = try #require(fixture.peer.inputSent.last)

    if synchronous {
        fixture.peer.forwardInput = { receive(.message(InputMessage($0.eventID, .notExecuted))) }
    }
    for _ in 0..<1_025 {
        fixture.controller.mouse(.move, at: position, in: picture)
        fixture.controller.displayFrame()
        if !synchronous {
            let failed = try #require(fixture.peer.inputSent.last)
            receive(.message(InputMessage(failed.eventID, .notExecuted)))
        }
    }
    try #require(fixture.peer.inputSent.count == 1_026)
    let failed = try #require(fixture.peer.inputSent.last)
    #expect(fixture.controller.inputEchoRTT == nil)

    fixture.peer.forwardInput = nil
    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    let nextSuccess = try #require(fixture.peer.inputSent.last)
    now = now.advanced(by: .milliseconds(20))
    receive(.message(InputMessage(failed.eventID, .notExecuted)))
    receive(.message(echo(for: failed)))
    #expect(fixture.controller.inputEchoRTT == nil)
    receive(.message(echo(for: pendingSuccess)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))
    now = now.advanced(by: .milliseconds(20))
    receive(.message(echo(for: nextSuccess)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(30))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(40))
}

@Test(.timeLimit(.minutes(1))) @MainActor func inputEchoRTTIgnoresRejectedAndCancelledInput() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let receive = try #require(fixture.peer.onInput)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 20, y: 30)
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.controller.displayFrame()
    let accepted = try #require(fixture.peer.inputSent.last)

    now = now.advanced(by: .milliseconds(10))
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.controller.displayFrame()
    let rejected = try #require(fixture.peer.inputAttempts.last)
    fixture.controller.releaseInput()
    #expect(fixture.peer.inputAttempts.last == InputMessage(rejected.eventID, .releaseAll))
    #expect(fixture.peer.inputSent == [accepted])
    now = now.advanced(by: .milliseconds(10))
    receive(.message(echo(for: rejected)))
    #expect(fixture.controller.inputEchoRTT == nil)
    receive(.message(echo(for: accepted)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))
}

@Test(.timeLimit(.minutes(1))) @MainActor func synchronousInputEchoRTTUsesSuccessfulRetryTime() async throws {
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let receive = try #require(fixture.peer.onInput)
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.move, at: CGPoint(x: 20, y: 30), in: CGRect(x: 0, y: 0, width: 100, height: 100))
    fixture.controller.displayFrame()
    let rejected = try #require(fixture.peer.inputAttempts.last)

    now = now.advanced(by: .seconds(1))
    fixture.peer.acceptInput = true
    fixture.peer.forwardInput = { message in
        now = now.advanced(by: .milliseconds(20))
        receive(.message(echo(for: message)))
    }
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent.last?.eventID == rejected.eventID)
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(20))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(20))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerReportsInboundVideoAndSelectedICEPairStatistics() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()

    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(id: "video", timestampSeconds: 10, framesPerSecond: 42, framesDecoded: 80,
                            bytesReceived: 1_000, packetsReceived: 200, packetsLost: 10,
                            recovery: .init(retransmittedPackets: 4, fecPacketsReceived: 6)),
        selectedCandidatePair: .init(localType: .host, remoteType: .serverReflexive, roundTripTimeSeconds: 0.025)
    )
    let first = try #require(await fixture.controller.sampleStatistics())
    #expect(first.framesPerSecond == 42)
    #expect(first.bitrateBitsPerSecond == nil)
    #expect(first.packetLoss == nil)
    #expect(first.roundTripTimeMilliseconds == 25)
    #expect(first.path == .direct)

    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(id: "video", timestampSeconds: 12, framesPerSecond: nil, framesDecoded: 200,
                            bytesReceived: 501_000, packetsReceived: 315, packetsLost: 15,
                            recovery: .init(retransmittedPackets: 12, fecPacketsReceived: 18)),
        selectedCandidatePair: .init(localType: .host, remoteType: .relay, roundTripTimeSeconds: 0.125)
    )
    let second = try #require(await fixture.controller.sampleStatistics())
    #expect(second.framesPerSecond == 60)
    #expect(second.bitrateBitsPerSecond == 2_000_000)
    #expect(second.packetLoss == 0.05)
    #expect(second.roundTripTimeMilliseconds == 125)
    #expect(second.path == .relay)
    #expect(second.connectionFields(inputEchoRTT: nil).contains {
        $0.label == "码率" && $0.value == "\(2.formatted()) 兆比特/秒"
    })
}

@Test @MainActor func sessionStatisticsShowDecodedQualityWhenAvailable() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let missing = try #require(await fixture.controller.sampleStatistics())
    #expect(missing.videoLatencyFields.contains { $0.label == "解码帧 QP" && $0.value == "—" })
    #expect(missing.videoLatencyFields.contains { $0.label == "画面清晰用时" && $0.value == "—" })

    fixture.peer.report = PeerStatistics(
        decodedVideoQuality: .init(qp: 22, averageQP: 24.5, clarityDuration: .milliseconds(145))
    )
    let measured = try #require(await fixture.controller.sampleStatistics())
    #expect(measured.videoLatencyFields.contains { $0.label == "解码帧 QP" && $0.value == 22.formatted() })
    #expect(measured.videoLatencyFields.contains { $0.label == "画面清晰用时" && $0.value == "\(145.formatted()) 毫秒" })

    fixture.peer.report = PeerStatistics(decodedVideoQuality: .init(
        qp: 23, averageQP: 24.5, clarityDuration: .milliseconds(150), isClarityDurationEstimated: true
    ))
    let estimated = try #require(await fixture.controller.sampleStatistics())
    #expect(estimated.videoLatencyFields.contains { $0.label == "画面清晰用时" && $0.value == "\(150.formatted()) 毫秒（估算）" })
}

@Test(.timeLimit(.minutes(1))) @MainActor func copiedDiagnosticsIdentifyTheInterfacesOfTheSelectedLocalTURNAllocations() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)

    let hostCandidate: [String: NSObject] = [
        "candidateType": "relay" as NSString, "networkAdapterType": "unknown" as NSString,
        "foundation": "351" as NSString, "protocol": "udp" as NSString,
        "address": "203.0.113.10" as NSString, "port": 49162 as NSNumber,
        "relatedAddress": "198.51.100.20" as NSString,
    ]
    var hostCandidates = LocalICECandidates()
    hostCandidates.add("candidate:11 1 udp 2122260223 192.168.1.20 51200 typ host generation 0 network-id 1")
    hostCandidates.add("candidate:12 1 udp 2122194687 10.0.1.20 51201 typ host generation 0 network-id 2")
    hostCandidates.add("candidate:351 1 udp 41885439 203.0.113.10 49161 typ relay raddr 198.51.100.20 rport 55200 generation 0 network-id 1")
    hostCandidates.add("candidate:351 1 udp 41754367 203.0.113.10 49162 typ relay raddr 198.51.100.20 rport 55201 generation 0 network-id 2")
    let hostAddresses: [String: VideoNetworkInterface] = ["192.168.1.20": .ethernet, "10.0.1.20": .wifi]
    let hostInterface = hostCandidates.networkInterface(for: hostCandidate) { hostAddresses[$0] }
    fixture.peer.onInput?(.hostVideoDiagnostics(.init(
        captureFramesPerSecond: 60, idleFrames: 0, networkInterface: hostInterface
    )))

    let controllerCandidate: [String: NSObject] = [
        "candidateType": "relay" as NSString, "networkType": "unknown" as NSString,
        "foundation": "352" as NSString, "protocol": "udp" as NSString,
        "address": "203.0.113.10" as NSString, "port": 49164 as NSNumber,
        "relatedAddress": "198.51.100.21" as NSString,
    ]
    var controllerCandidates = LocalICECandidates()
    controllerCandidates.add("candidate:352 1 udp 41754367 203.0.113.10 49164 typ relay raddr 198.51.100.21 rport 55202 generation 0 network-id 2")
    controllerCandidates.add("candidate:14 1 udp 2122194687 192.168.2.21 51204 typ host generation 0 network-id 2")
    let controllerInterface = controllerCandidates.networkInterface(for: controllerCandidate) {
        $0 == "192.168.2.21" ? .ethernet : nil
    }
    fixture.peer.report = PeerStatistics(selectedCandidatePair: .init(
        localType: .relay, remoteType: .relay, roundTripTimeSeconds: 0.02, localNetworkInterface: controllerInterface
    ))

    let statistics = try #require(await fixture.controller.sampleStatistics())
    let text = statistics.diagnosticsText(inputEchoRTT: nil)
    #expect(text.contains("主机网络接口：Wi-Fi"))
    #expect(text.contains("控制端网络接口：有线"))
    #expect(text.contains("连接路径：中继"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerLogsAndCopiesVideoLatencyWithoutOpeningStatistics() async throws {
    @MainActor final class Renderer {
        var intervalSeconds: Double? = 1.0 / 30
    }
    let renderer = Renderer()
    let log = AsyncStream.makeStream(of: String.self)
    defer { log.continuation.finish() }
    var now = ContinuousClock.now
    let fixture = try await ControllerFixture(
        now: { now }, renderIntervalSeconds: { renderer.intervalSeconds },
        logVideoDiagnostics: { log.continuation.yield($0) }
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    for offset in 1...3 {
        now += .seconds(1.0 / 60)
        fixture.controller.mouse(.move, at: CGPoint(x: offset, y: offset), in: picture)
        fixture.controller.displayFrame()
    }
    #expect(fixture.peer.inputSent.count == 3)
    let lastMove = try #require(fixture.peer.inputSent.last)
    now += .milliseconds(12)
    fixture.peer.onInput?(.message(InputMessage(lastMove.eventID, .echo)))
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(12))
    fixture.peer.onInput?(.hostVideoDiagnostics(.init(
        captureFramesPerSecond: 57.5, idleFrames: 20,
        outbound: .init(id: "send", timestampSeconds: 5, framesEncoded: 50, totalEncodeTime: 0.3),
        networkInterface: .wifi, encoderAcceleration: .hardware
    )))
    let pair = PeerStatistics.CandidatePair(
        localType: .host, remoteType: .host, roundTripTimeSeconds: 0.024, localNetworkInterface: .ethernet
    )
    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(
            id: "receive", timestampSeconds: 4, framesPerSecond: nil, framesDecoded: 0,
            bytesReceived: nil, packetsReceived: nil, packetsLost: nil,
            jitterBufferDelay: 0, jitterBufferEmittedCount: 0, totalDecodeTime: 0, totalProcessingDelay: 0
        ), selectedCandidatePair: pair
    )
    let empty = try #require(await fixture.controller.sampleStatistics())
    #expect(empty.jitterBufferMilliseconds == nil)
    #expect(empty.decodeMilliseconds == nil)
    #expect(empty.processingMilliseconds == nil)
    #expect(empty.estimatedLatencyMilliseconds == nil)

    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(
            id: "receive", timestampSeconds: 5, framesPerSecond: 60, framesDecoded: 50,
            bytesReceived: nil, packetsReceived: nil, packetsLost: nil,
            jitterBufferDelay: 0.8, jitterBufferEmittedCount: 100, totalDecodeTime: 0.2, totalProcessingDelay: 1,
            framesDropped: 7, stalls: VideoStalls(count: 2, duration: .milliseconds(750)), decoderImplementation: "VideoToolbox",
            jitterBufferTargetDelay: 1.2, frameWidth: 1280, frameHeight: 720,
            recovery: .init(nackCount: 12, pliCount: 3, firCount: 0, retransmittedPackets: 9,
                            fecPacketsReceived: 40, observedFECRecoveries: 2)
        ), selectedCandidatePair: pair
    )
    var logs = log.stream.makeAsyncIterator()
    let message = try #require(await logs.next())
    let statistics = try #require(fixture.controller.sessionStatistics)
    #expect(statistics.jitterBufferMilliseconds == 8)
    #expect(statistics.decodeMilliseconds == 4)
    #expect(statistics.processingMilliseconds == 20)
    #expect(abs((statistics.estimatedLatencyMilliseconds ?? 0) - 63.333333) < 0.000001)
    let overlay = statistics.connectionFields(inputEchoRTT: fixture.controller.inputEchoRTT) + statistics.videoLatencyFields
    for (label, value) in [
        ("帧率", "\(60.formatted()) 帧/秒"),
        ("网络往返延迟", "\(24.formatted()) 毫秒"),
        ("输入回显平均", "\(12.formatted()) 毫秒"),
        ("估算单程延迟", "\(63.33.formatted()) 毫秒"),
        ("卡顿总时长", "\(0.75.formatted()) 秒"),
        ("编码器", "硬件"),
    ] {
        #expect(overlay.contains { $0.label == label && $0.value == value }, "\(label)：\(value)")
    }
    let estimate = "估算单程延迟：\(63.33.formatted()) ms"
    #expect(message.contains(estimate))
    let text = statistics.diagnosticsText(inputEchoRTT: fixture.controller.inputEchoRTT)
    for line in [
        estimate, "渲染一帧估算：\(33.33.formatted()) ms",
        "WebRTC RTT：\(24.formatted()) ms",
        "主机网络接口：Wi-Fi", "控制端网络接口：有线", "连接路径：直连",
        "采集帧率：\(57.5.formatted()) fps", "静止跳过帧：20", "平均编码耗时：6 ms",
        "累计丢帧：7", "卡顿次数：2", "卡顿总时长：\(0.75.formatted()) s", "解码器：VideoToolbox", "编码器：硬件",
        "分辨率：1280 × 720", "抖动缓冲目标：12 ms",
        "NACK：12", "RTX 重传包：9", "FEC 冗余包：40", "FEC 丢弃包：—", "FEC 恢复包：≥2", "PLI：3", "FIR：0",
    ] {
        #expect(text.contains(line))
    }
    renderer.intervalSeconds = nil
    let withoutRenderer = try #require(await fixture.controller.sampleStatistics())
    #expect(withoutRenderer.estimatedLatencyMilliseconds == nil)

    renderer.intervalSeconds = 1.0 / 30
    now += .seconds(10)
    let expired = try #require(await fixture.controller.sampleStatistics())
    #expect(expired.estimatedLatencyMilliseconds == nil)
    #expect(expired.decodeMilliseconds == 4)
    #expect(expired.diagnosticsText(inputEchoRTT: nil).contains("编码器：未知"))
    let exported = try #require(fixture.controller.sessionDiagnosticsText)
    #expect(exported == expired.diagnosticsText(inputEchoRTT: fixture.controller.inputEchoRTT))

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
    #expect(fixture.controller.sessionStatistics == nil)
    #expect(fixture.controller.sessionDiagnosticsText == exported)

    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    #expect(fixture.controller.sessionDiagnosticsText == "本次会话暂无统计。")
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-2", reason: .peerEnded)))
    #expect(fixture.controller.sessionDiagnosticsText == "本次会话暂无统计。")
}

@Test(.timeLimit(.minutes(1))) @MainActor func reconnectingStartsFreshAndDiscardsStatisticsFromTheClosedSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()

    func report(at timestamp: Double, bytes: Double) -> PeerStatistics {
        PeerStatistics(inboundVideo: .init(
            id: "video", timestampSeconds: timestamp, framesPerSecond: nil, framesDecoded: nil,
            bytesReceived: bytes, packetsReceived: nil, packetsLost: nil
        ))
    }

    fixture.peer.report = report(at: 10, bytes: 100)
    _ = await fixture.controller.sampleStatistics()
    let started = AsyncStream.makeStream(of: Void.self)
    let response = AsyncStream.makeStream(of: PeerStatistics.self)
    defer { response.continuation.finish() }
    fixture.peer.onReadStatistics = {
        started.continuation.finish()
        var reports = response.stream.makeAsyncIterator()
        return await reports.next() ?? PeerStatistics()
    }
    let oldRead = Task { await fixture.controller.sampleStatistics() }
    var requests = started.stream.makeAsyncIterator()
    _ = await requests.next()

    fixture.peer.onReadStatistics = nil
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
    #expect(fixture.controller.sessionStatistics == nil)
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    fixture.peer.report = report(at: 60, bytes: 500_000)
    let reopened = try #require(await fixture.controller.sampleStatistics())
    #expect(reopened.bitrateBitsPerSecond == nil)

    response.continuation.yield(report(at: 11, bytes: 200))
    #expect(await oldRead.value == nil)
    fixture.peer.report = report(at: 61, bytes: 650_000)
    let next = try #require(await fixture.controller.sampleStatistics())
    #expect(next.bitrateBitsPerSecond == 1_200_000)
}

@MainActor private final class FakeKeyboardTap: KeyboardEventTap {
    var permitted = true
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?
    private(set) var interrupt: (@MainActor (KeyboardEventTapInterruption) -> Void)?

    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void
    ) -> Bool {
        guard permitted else { return false }
        receive = receiving
        interrupt = interrupted
        return true
    }

    func stop() {
        receive = nil
        interrupt = nil
    }

    func key(_ key: PhysicalKey, down: Bool = true, repeatKey: Bool = false, shortcutModifiers: Bool = false) -> Bool {
        send(ControllerKeyEvent(key: key, isDown: down, isRepeat: repeatKey,
                                hasCaptureShortcutModifiers: shortcutModifiers))
    }

    func send(_ input: ControllerKeyEvent) -> Bool { receive?(input) ?? false }
}

@MainActor private final class FakeControllerPermissionAccess: ControllerPermissionAccess {
    var accessibilityGranted: Bool
    private(set) var authorizationRequests = 0
    private(set) var settingsURLs: [URL] = []
    var resetResult = AccessibilityResetResult.reset
    var onReset: (() -> Void)?
    private(set) var resets = 0

    init(granted: Bool = true) { accessibilityGranted = granted }

    func requestAuthorization() { authorizationRequests += 1 }
    func openSettings(_ url: URL) { settingsURLs.append(url) }
    func resetAccessibility() async -> AccessibilityResetResult {
        resets += 1
        onReset?()
        return resetResult
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionKeyboardControlAuthorizesAndReflectsTheTapResult() async throws {
    let access = FakeControllerPermissionAccess(granted: false)
    let keyboard = FakeKeyboardTap()
    keyboard.permitted = false
    let fixture = try await ControllerFixture(keyboard: keyboard, access: access)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    var permissionsOpened = 0
    let showPermissions = { permissionsOpened += 1 }

    #expect(controller.sessionKeyboardControl == .authorizationRequired)
    controller.activateSessionKeyboardControl(showPermissions: showPermissions)
    #expect(access.authorizationRequests == 1)
    #expect(access.settingsURLs == [PrivacySettings.accessibility.url])
    #expect(permissionsOpened == 0)

    access.accessibilityGranted = true
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(controller.sessionKeyboardControl == .captureFailed)
    #expect(controller.accessibilityActions.contains(.resetAccessibility))
    controller.activateSessionKeyboardControl(showPermissions: showPermissions)
    #expect(permissionsOpened == 1)
    #expect(access.authorizationRequests == 1)

    keyboard.permitted = true
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(controller.sessionKeyboardControl == .forwarding)
    controller.activateSessionKeyboardControl(showPermissions: showPermissions)
    #expect(controller.sessionKeyboardControl == .forwardingOff)
    #expect(!keyboard.key("KeyA"))
    #expect(permissionsOpened == 1)
    controller.activateSessionKeyboardControl(showPermissions: showPermissions)
    #expect(controller.sessionKeyboardControl == .forwarding)

    controller.setSessionWindowFocused(false)
    #expect(controller.sessionKeyboardControl == .waiting)
}

@Test(.timeLimit(.minutes(1))) @MainActor func capturesAndForwardsPhysicalKeysOnlyInTheFocusedSession() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    controller.setSessionWindowFocused(true)
    #expect(!controller.keyboardCaptureAvailable)
    fixture.peer.onInput?(.opened)
    #expect(!controller.keyboardCaptureAvailable)
    #expect(!keyboard.key("KeyA"))
    controller.setSessionPictureReady(true)
    #expect(controller.keyboardCaptureAvailable)
    #expect(controller.keyboardCaptureActive)
    #expect(keyboard.key("MetaRight"))
    #expect(keyboard.key("Tab"))
    #expect(keyboard.key("Tab", down: false))
    #expect(keyboard.key("MetaRight", down: false))

    controller.setSessionWindowFocused(false)
    #expect(!controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .keyDown("MetaRight")), InputMessage(2, .keyDown("Tab")),
        InputMessage(3, .keyUp("Tab")), InputMessage(4, .keyUp("MetaRight")),
        InputMessage(5, .releaseAll),
    ])

    controller.setSessionWindowFocused(true)
    #expect(controller.keyboardCaptureActive)
    #expect(keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.last == InputMessage(6, .keyDown("KeyA")))
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureShortcutStaysLocalAndReleasesKeysWhenTurningOff() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    #expect(keyboard.key("ControlRight"))
    #expect(keyboard.key("AltLeft"))
    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(fixture.controller.keyboardCaptureStatus == .enabled)
    #expect(keyboard.key("Escape", repeatKey: true, shortcutModifiers: true))
    #expect(keyboard.key("Escape", down: false, shortcutModifiers: true))
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("MetaLeft"), .keyDown("ControlRight"), .keyDown("AltLeft"), .releaseAll,
    ])

    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("Escape", down: false, shortcutModifiers: true))
    #expect(keyboard.key("MetaLeft", down: false))
    #expect(keyboard.key("ControlRight", down: false))
    #expect(keyboard.key("AltLeft", down: false))
    #expect(keyboard.key("KeyA"))
    fixture.controller.setKeyboardCapture(false)
    #expect(keyboard.key("KeyA", down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("MetaLeft"), .keyDown("ControlRight"), .keyDown("AltLeft"), .releaseAll,
        .keyDown("KeyA"), .releaseAll,
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func manualCapturePreferenceSurvivesRefocusAndLaterSessions() async throws {
    let keyboard = FakeKeyboardTap()
    var savedPreference: Bool?
    let fixture = try await ControllerFixture(keyboard: keyboard, saveKeyboardCapturePreference: { savedPreference = $0 })
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller

    controller.setKeyboardCapture(false)
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(!controller.keyboardCaptureActive)

    await controller.disconnect()
    try await fixture.startFocusedSession()
    #expect(!controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(savedPreference == false)

    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(controller.keyboardCaptureActive)
    #expect(savedPreference == true)
}

@Test(.timeLimit(.minutes(1))) @MainActor func refocusWaitsForOutstandingReleaseBeforeCapturing() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    fixture.peer.rejectedAction = .releaseAll
    fixture.controller.setSessionWindowFocused(false)
    fixture.controller.setSessionWindowFocused(true)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("MetaLeft"))])

    fixture.peer.rejectedAction = nil
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("KeyB"))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("MetaLeft"), .releaseAll, .keyDown("KeyB")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureRequiresAccessibilityAndStopsWhenInputCloses() async throws {
    let keyboard = FakeKeyboardTap()
    keyboard.permitted = false
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    #expect(fixture.controller.keyboardCaptureStatus == .sessionOnly)
    try await fixture.startFocusedSession()

    #expect(fixture.controller.keyboardCaptureStatus == .captureFailed)
    #expect(fixture.controller.keyboardCaptureStatus.label == "截获失败")
    #expect(fixture.controller.accessibilityActions == [.resetAccessibility])
    #expect(!fixture.controller.keyboardCaptureAvailable)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.isEmpty)

    fixture.controller.setSessionWindowFocused(false)
    #expect(fixture.controller.keyboardCaptureStatus == .captureFailed)
    keyboard.permitted = true
    fixture.controller.setSessionWindowFocused(true)
    #expect(fixture.controller.keyboardCaptureStatus == .enabled)
    #expect(fixture.controller.accessibilityActions.isEmpty)
    fixture.controller.setKeyboardCapture(true)
    #expect(keyboard.key("KeyA"))
    fixture.peer.onInput?(.closed)
    #expect(fixture.controller.keyboardCaptureStatus == .disabled)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyB"))
    #expect(fixture.peer.inputSent.map(\.action) == [.releaseAll, .keyDown("KeyA")])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func releaseDropsUnsentKeystrokesDuringBackpressure(losesFocus: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    fixture.peer.rejectOnce = .keyDown("KeyQ")
    #expect(keyboard.key("KeyQ"))
    fixture.peer.rejectOnce = .releaseAll
    if losesFocus {
        fixture.controller.setSessionWindowFocused(false)
    } else {
        fixture.controller.setKeyboardCapture(false)
    }

    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("MetaLeft")), InputMessage(2, .releaseAll)])
}

@Test(.timeLimit(.minutes(1)), arguments: KeyboardEventTapInterruption.allCases)
@MainActor func tapInterruptionReleasesKeysAndAllowsRecaptureWithoutRefocus(
    reason: KeyboardEventTapInterruption
) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    keyboard.interrupt?(reason)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(fixture.controller.keyboardCaptureAvailable)
    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("MetaLeft"), .releaseAll, .keyDown("KeyA")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func inactiveKeyboardTapInterruptionKeepsMouseDrag() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, keyboardCapturePreferred: false)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.5, y: 0.5)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    keyboard.interrupt?(.tapDisabledByUserInput)
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)

    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, point), .up(.left, 1, point)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatingEscapeCannotSendTheLocalShortcut() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("Escape"))
    #expect(keyboard.key("Escape", repeatKey: true, shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("Escape", down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("Escape"), .keyUp("Escape")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func capturedVendorKeyDownsAndUpsKeepDistinctIdentities() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let first = PhysicalKey(macOSKey: .init(.auxiliary, 23))
    let second = PhysicalKey(macOSKey: .init(.virtual, 200))
    #expect(keyboard.key(first))
    #expect(keyboard.key(second))
    #expect(keyboard.key(first, down: false))
    #expect(keyboard.key(second, down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown(first), .keyDown(second), .keyUp(first), .keyUp(second)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func reliableInputBypassesTheMovementCapacityLimit() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.25, y: 0.25)
    fixture.peer.hasInputBufferCapacity = false
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)

    let expected = [
        InputMessage(1, .keyDown("ShiftLeft")),
        InputMessage(2, .down(.left, 1, point)),
        InputMessage(3, .up(.left, 1, point)),
    ]
    #expect(fixture.peer.inputSent == expected)
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(fixture.peer.inputSent == expected)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func openingInputChannelFlushesClicksEvenAfterALongWait(rejectFirstSend: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.25, y: 0.25)
    fixture.peer.acceptInput = false
    fixture.peer.hasInputBufferCapacity = false
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    try await Task.sleep(for: .milliseconds(275))
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputAttempts.isEmpty)

    fixture.peer.acceptInput = true
    if rejectFirstSend { fixture.peer.rejectOnce = .down(.left, 1, point) }
    fixture.peer.onInput?(.opened)
    let up = InputMessage(2, .up(.left, 1, point))
    if rejectFirstSend {
        #expect(fixture.peer.inputSent.isEmpty)
        #expect(await fixture.peer.waitForInput(up.action) == up)
    }
    #expect(fixture.peer.inputSent == [InputMessage(1, .down(.left, 1, point)), up])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func cancelledClicksAreNotReplayedWhenConnecting(closesChannel: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()

    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.25, y: 0.25)
    controller.setSessionWindowFocused(true)
    fixture.peer.acceptInput = false
    controller.mouse(.down(.left, 1), at: point, in: picture)
    controller.mouse(.up(.left, 1), at: point, in: picture)
    if closesChannel {
        fixture.peer.onInput?(.closed)
    } else {
        controller.setSessionWindowFocused(false)
    }
    #expect(fixture.peer.inputAttempts.isEmpty)

    fixture.peer.acceptInput = true
    fixture.peer.onInput?(.opened)
    #expect(!controller.keyboardCaptureAvailable)
    #expect(fixture.peer.inputSent == (closesChannel ? [] : [InputMessage(1, .releaseAll)]))
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func captureStopsAndReleasesSentInputAfterAReliableSendStalls(queuesKeys: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.25, y: 0.25)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    #expect(keyboard.key("MetaLeft"))
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.peer.rejectedAction = .up(.left, 1, point)
    let blockedAt = ContinuousClock.now
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.down(.right, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.right, 1), at: point, in: picture)
    if queuesKeys {
        #expect(keyboard.key("KeyQ"))
        #expect(keyboard.key("KeyQ", down: false))
        #expect(keyboard.key("MetaLeft", down: false))
    }
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(3, .releaseAll))
    #expect(blockedAt.duration(to: .now) >= .milliseconds(250))
    #expect(!fixture.controller.keyboardCaptureActive)
    fixture.peer.rejectedAction = nil
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .keyDown("MetaLeft")),
        InputMessage(2, .down(.left, 1, point)),
        InputMessage(3, .releaseAll),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func stalledMouseInputCancelsEvenWithKeyboardCaptureOff() async throws {
    let fixture = try await ControllerFixture(keyboardCapturePreferred: false)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.5, y: 0.5)
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.peer.rejectedAction = .up(.left, 1, point)
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.down(.right, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.right, 1), at: point, in: picture)

    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))
    #expect(fixture.peer.inputSent == [InputMessage(1, .down(.left, 1, point)), InputMessage(2, .releaseAll)])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func newInputWaitsForReleaseRetryOrChannelClose(closesChannel: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.5, y: 0.5)
    fixture.peer.rejectedAction = .releaseAll
    controller.setKeyboardCapture(false)
    controller.setKeyboardCapture(true)
    controller.mouse(.move, at: point, in: picture)
    #expect(keyboard.key("KeyA"))
    #expect(keyboard.key("KeyA", down: false))
    controller.displayFrame()
    controller.displayFrame()
    #expect(fixture.peer.inputAttempts.map(\.action) == [.releaseAll])

    try await Task.sleep(for: .milliseconds(350))
    #expect(fixture.peer.inputSent.isEmpty)
    if closesChannel { fixture.peer.onInput?(.closed) }
    fixture.peer.rejectedAction = nil

    if closesChannel {
        let attemptsAtClose = fixture.peer.inputAttempts
        try await Task.sleep(for: .milliseconds(275))
        controller.displayFrame()
        #expect(!controller.keyboardCaptureActive)
        #expect(fixture.peer.inputAttempts == attemptsAtClose)
        #expect(fixture.peer.inputSent.isEmpty)
    } else {
        #expect(await fixture.peer.waitForInput(.keyUp("KeyA")) == InputMessage(4, .keyUp("KeyA")))
        #expect(controller.keyboardCaptureActive)
        #expect(fixture.peer.inputSent == [
            InputMessage(1, .releaseAll), InputMessage(2, .move(point)),
            InputMessage(3, .keyDown("KeyA")), InputMessage(4, .keyUp("KeyA")),
        ])
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func aSecondCancellationKeepsTheReleaseBackoff() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.peer.rejectedAction = .releaseAll
    controller.setKeyboardCapture(false)
    controller.mouse(.down(.left, 1), at: .zero, in: picture)
    controller.mouse(.up(.left, 1), at: .zero, in: picture)
    controller.setSessionWindowFocused(false)
    #expect(fixture.peer.inputAttempts.map(\.action) == [.releaseAll])

    fixture.peer.rejectedAction = nil
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(1, .releaseAll))
    #expect(fixture.peer.inputSent == [InputMessage(1, .releaseAll)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func aLateRetryThatSucceedsKeepsCaptureActive() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    fixture.peer.rejectOnce = .keyDown("KeyA")
    #expect(keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.isEmpty)

    // Delay the main actor's retry after the channel's one-time refusal.
    func delayFrame() { Thread.sleep(forTimeInterval: 0.275) }
    delayFrame()
    fixture.controller.displayFrame()

    #expect(fixture.controller.keyboardCaptureActive)
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("KeyA"))])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func arrowRepeatKeepsItsPlaceDuringBriefBackpressure(alreadyQueued: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.25, y: 0.25)
    let click: InputMessage.Action = .down(.left, 1, point)
    let repeatArrow: InputMessage.Action = .keyDown("ArrowDown", repeatKey: true)
    #expect(keyboard.key("ArrowDown"))
    if alreadyQueued {
        fixture.peer.acceptInput = false
        fixture.controller.mouse(.down(.left, 1), at: point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    } else {
        fixture.peer.rejectOnce = repeatArrow
    }

    #expect(keyboard.key("ArrowDown", repeatKey: true))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("ArrowDown"))])
    fixture.peer.acceptInput = true
    #expect(keyboard.key("ArrowDown", down: false))
    #expect(fixture.controller.keyboardCaptureActive)
    let expected: [InputMessage.Action] = [.keyDown("ArrowDown")] + (alreadyQueued ? [click] : []) +
        [repeatArrow, .keyUp("ArrowDown")]
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossCancelsClicksThatDependedOnAnUnsentModifierRelease() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    #expect(keyboard.key("MetaLeft"))

    fixture.peer.acceptInput = false
    #expect(keyboard.key("MetaLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: CGPoint(x: 25, y: 25),
                             in: CGRect(x: 0, y: 0, width: 100, height: 100))
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("MetaLeft"), .releaseAll])
}

private enum InputCancellation: CaseIterable {
    case focusLossDuringDrag
    case focusLossWithRejectedButtonUp
    case captureOffWithRejectedButtonUp
}

@Test(.timeLimit(.minutes(1)), arguments: InputCancellation.allCases)
@MainActor private func cancellationReleasesOnlyTheInputTheHostReceived(trigger: InputCancellation) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    var injectedKeys: [PostedKeyEvent] = []
    var injectedMouse: [PostedMouseEvent] = []
    var releasedWithoutModifier = false
    var rejectKeyUpOnce = trigger == .focusLossDuringDrag
    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    let hostPeer = BufferedHostPeer { frame in
        if let echo = try? JSONDecoder().decode(InputMessage.self, from: frame) {
            echoes.continuation.yield(echo)
        }
    }
    fixture.peer.forwardInput = { [weak hostPeer] message in hostPeer?.onInput?(.message(message)) }
    let host = HostSessionEngine(capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: { event in
        injectedMouse.append(event)
        if event.kind == .up(.left) { releasedWithoutModifier = injectedKeys.last?.isDown == false }
        return true
    }, injectKey: { event in
        if !event.isDown, rejectKeyUpOnce {
            rejectKeyUpOnce = false
            return false
        }
        injectedKeys.append(event)
        return true
    }, makePeer: { _, _ in hostPeer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let click = CGPoint(x: 0.75, y: 0.75)
    let queuesDrag = trigger == .focusLossDuringDrag
    let modifier: PhysicalKey = queuesDrag ? "ShiftLeft" : "MetaLeft"
    #expect(keyboard.key(modifier))
    controller.mouse(.down(.left, 1), at: start, in: picture)

    if queuesDrag {
        fixture.peer.acceptInput = false
        #expect(keyboard.key(modifier, down: false))
        controller.mouse(.move, at: end, in: picture)
    } else {
        fixture.peer.rejectedAction = .up(.left, 1, end)
    }
    controller.mouse(.up(.left, 1), at: end, in: picture)
    if queuesDrag {
        controller.mouse(.down(.left, 1), at: click, in: picture)
        controller.mouse(.up(.left, 1), at: click, in: picture)
        fixture.peer.acceptInput = true
    }

    if trigger == .captureOffWithRejectedButtonUp {
        controller.setKeyboardCapture(false)
    } else {
        controller.setSessionWindowFocused(false)
    }
    controller.displayFrame()
    #expect(!controller.keyboardCaptureActive)
    try #require(fixture.peer.inputSent == [
        InputMessage(1, .keyDown(modifier)),
        InputMessage(2, .down(.left, 1, start)),
        InputMessage(3, .releaseAll),
    ])

    var returned = echoes.stream.makeAsyncIterator()
    for input in fixture.peer.inputSent {
        #expect(await returned.next() == echo(for: input))
    }
    #expect(injectedKeys.map(\.isDown) == [true, false])
    #expect(releasedWithoutModifier)
    let hostStart = CGPoint(x: 200, y: 112.5)
    #expect(injectedMouse.map(\.kind) == [.down(.left), .up(.left)])
    #expect(injectedMouse.map(\.point) == [hostStart, hostStart])
    #expect(injectedMouse.map(\.clickCount) == [1, 1])
    let modifierFlag: CGEventFlags = queuesDrag ? .maskShift : .maskCommand
    #expect(injectedMouse.map { $0.flags.contains(modifierFlag) } == [true, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func draggedMoveKeepsTheModifierHeldWhenItOccurred() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.controller.mouse(.move, at: CGPoint(x: 0.5, y: 0.5), in: picture)
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    fixture.controller.displayFrame()
    fixture.controller.mouse(.up(.left, 1), at: end, in: picture)

    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("ShiftLeft"), .down(.left, 1, start), .move(end), .keyUp("ShiftLeft"), .up(.left, 1, end),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func escapeFollowsThePendingDragBeforeTheNextFrame() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("Escape"))

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)),
        InputMessage(2, .move(end)),
        InputMessage(3, .keyDown("Escape")),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func eachModifierTransitionFollowsItsLatestMove(stalled: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let first = CGPoint(x: 0.5, y: 0.5)
    let latest = CGPoint(x: 0.75, y: 0.75)
    controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.peer.acceptInput = !stalled
    controller.mouse(.move, at: first, in: picture)
    #expect(keyboard.key("ShiftLeft"))
    controller.mouse(.move, at: latest, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))

    if stalled {
        #expect(fixture.peer.inputSent == [InputMessage(1, .down(.left, 1, start))])
        fixture.peer.acceptInput = true
        #expect(await fixture.peer.waitForInput(.keyUp("ShiftLeft")) == InputMessage(5, .keyUp("ShiftLeft")))
    }
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)), InputMessage(2, .move(first)),
        InputMessage(3, .keyDown("ShiftLeft")), InputMessage(4, .move(latest)), InputMessage(5, .keyUp("ShiftLeft")),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func shortDragKeepsItsMoveBeforeReleaseAndLaterHover(stalled: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let hover = CGPoint(x: 0.75, y: 0.75)

    fixture.peer.acceptInput = !stalled
    controller.mouse(.down(.left, 1), at: start, in: picture)
    controller.mouse(.move, at: end, in: picture)
    controller.mouse(.up(.left, 1), at: end, in: picture)
    controller.mouse(.move, at: hover, in: picture)
    let down: InputMessage.Action = .down(.left, 1, start)
    let up: InputMessage.Action = .up(.left, 1, end)
    let drag: [InputMessage.Action] = [down, .move(end), up]
    #expect(fixture.peer.inputSent.map(\.action) == (stalled ? [] : drag))
    fixture.peer.acceptInput = true
    controller.displayFrame()
    let expected = drag + [.move(hover)]
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossDropsPendingMovesAndButtonUp(queuesMouseUp: Bool) async throws {
    let fixture = try await ControllerFixture(keyboard: FakeKeyboardTap())
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let hover = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.controller.mouse(.move, at: end, in: picture)

    if queuesMouseUp {
        fixture.peer.acceptInput = false
        fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
        fixture.controller.mouse(.move, at: hover, in: picture)
        fixture.peer.acceptInput = true
    }
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, start), .releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossDropsQueuedKeysAndTheirDragPosition(queuesMouseUp: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("Escape"))
    if queuesMouseUp {
        fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
    }
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, start), .releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossDropsEntireQueuedClick(capturesKeyboard: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, keyboardCapturePreferred: capturesKeyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.25, y: 0.25)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    if capturesKeyboard {
        #expect(keyboard.key("KeyA"))
    }
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    fixture.controller.setSessionWindowFocused(false)

    fixture.peer.acceptInput = true
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(1, .releaseAll))
    #expect(fixture.peer.inputSent == [InputMessage(1, .releaseAll)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossDropsModifiedAndIndependentClicks() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let modified = CGPoint(x: 0.25, y: 0.25)
    let independent = CGPoint(x: 0.75, y: 0.75)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.peer.acceptInput = false
    #expect(keyboard.key("MetaLeft"))
    fixture.controller.mouse(.down(.left, 1), at: modified, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: modified, in: picture)
    #expect(keyboard.key("MetaLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: independent, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: independent, in: picture)
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent == [InputMessage(1, .releaseAll)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossEndsSentDragAndDropsTheIndependentClick() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let click = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.acceptInput = false
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: click, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: click, in: picture)
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)), InputMessage(2, .releaseAll),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerRegistersWithInstallationIDAndName() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    #expect(fixture.connection.sent == [
        SignalingMessage(.registerController(name: "MacBook", installationID: "install-1"), sessionResume: .init()),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerListsOnlineAndOfflineHosts() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let offlineHost = Device(role: .host, name: "Offline", installationID: "mini-2", online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([
        fixture.host,
        offlineHost,
        Device(role: .controller, name: "MacBook", installationID: "install-1", online: true),
    ])))
    #expect(fixture.controller.hosts == [fixture.host, offlineHost])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostStaysListedAndCanStartAnotherSessionAfterReregistering() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    let connection = fixture.connection
    let host = fixture.host
    let offlineHost = Device(role: .host, name: host.name, installationID: host.installationID, online: false)
    let request = SignalingMessage(.sessionRequest(hostInstallationID: host.installationID))

    #expect(controller.hosts == [host])
    try await fixture.startSession()

    try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    try await connection.deliver(SignalingMessage(.deviceList([offlineHost])))
    #expect(controller.hosts == [offlineHost])
    #expect(try await !controller.requestSession(with: offlineHost))
    #expect(try await !controller.requestSession(with: host))
    #expect(controller.state == .disconnected(.hostDisconnected))
    #expect(connection.sent.filter { $0.kind == .sessionRequest } == [request])

    try await connection.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.hosts == [host])
    try #require(await controller.requestSession(with: host))
    #expect(connection.sent.filter { $0.kind == .sessionRequest } == [request, request])
}

@Test(.timeLimit(.minutes(1))) @MainActor func selectingHostRequestsItsSessionOnce() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let other = Device(role: .host, name: "Other", installationID: "mini-3", online: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host, other])))
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    #expect(try await !fixture.controller.requestSession(with: other))
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    #expect(Array(fixture.connection.sent.dropFirst()) == [SignalingMessage(.sessionRequest(hostInstallationID: "mini-1"))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatedOfferReceivesOneAnswer() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let offer = SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer"))
    try await fixture.connection.deliver(offer)
    try await fixture.connection.deliver(offer)

    var replies = fixture.connection.answers.stream.makeAsyncIterator()
    try #require(await replies.next() != nil)
    #expect(fixture.peer.steps == ["remote-offer", "answer"])
    let answers = fixture.connection.sent.filter {
        if case .answer = $0.payload { return true }
        return false
    }
    #expect(answers == [SignalingMessage(.answer(sessionID: "session-1", sdp: "local-answer"))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingEndAllowsRegistrationAndNewSessionAtSameAddress() async throws {
    let first = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    var connections = [first, restored]
    let firstPeer = AnswerPeer()
    let newPeer = AnswerPeer()
    var peers = [firstPeer, newPeer]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1",
        makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { address in
            #expect(address == "server")
            return connections.isEmpty ? nil : connections.removeFirst()
        }
    )
    defer {
        first.finish()
        restored.finish()
    }

    controller.connect(to: "server")
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    first.finish()
    var closure = firstPeer.closure.stream.makeAsyncIterator()
    _ = await closure.next()
    #expect(controller.state == .disconnected(.serverUnreachable))
    #expect(controller.hosts.isEmpty)
    #expect(try await !controller.requestSession(with: host))

    controller.name = "改名后的控制端"
    controller.connect(to: "server")
    try await restored.waitForRegistration()
    #expect(restored.sent == [ControllerSignaling.registration(name: "改名后的控制端", installationID: "install-1")])
    try await restored.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.hosts == [host])

    try #require(await controller.requestSession(with: host))
    #expect(restored.sent.last == SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")))
    try await restored.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    let reportPath = try #require(newPeer.onPathChange)
    await reportPath(.direct)
    #expect(controller.state == .direct)
}

@Test(.timeLimit(.minutes(1))) @MainActor func savingSameAddressWhileConnectedKeepsTheRegistrationAndSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let reportPath = try #require(fixture.peer.onPathChange)
    await reportPath(.direct)

    fixture.controller.name = "设置中的新名称"
    fixture.controller.connect(to: "server")
    fixture.controller.connect(to: "server")

    #expect(fixture.controller.state == .direct)
    #expect(fixture.controller.hosts == [fixture.host])
    #expect(!fixture.peer.closed)
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    #expect(fixture.connection.sent == [
        ControllerSignaling.registration(name: "MacBook", installationID: "install-1"),
        SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func mouseFramePreservesButtonOrderAndCoalescesEachMoveSegment() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 0, y: 50, width: 200, height: 100)
    let controller = fixture.controller

    controller.mouse(.down(.right, 1), at: CGPoint(x: 100, y: 10), in: picture)
    controller.mouse(.move, at: CGPoint(x: 20, y: 80), in: picture)
    controller.mouse(.move, at: CGPoint(x: 50, y: 75), in: picture)
    #expect(fixture.peer.inputSent.isEmpty)
    controller.mouse(.down(.left, 2), at: CGPoint(x: 60, y: 90), in: picture)
    controller.mouse(.move, at: CGPoint(x: 70, y: 100), in: picture)
    controller.mouse(.move, at: CGPoint(x: 150, y: 125), in: picture)
    controller.mouse(.move, at: CGPoint(x: 150, y: 180), in: picture)
    controller.displayFrame()
    controller.mouse(.up(.left, 2), at: CGPoint(x: 150, y: 125), in: picture)
    controller.displayFrame()

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .move(CGPoint(x: 0.25, y: 0.25))),
        InputMessage(2, .down(.left, 2, CGPoint(x: 0.3, y: 0.4))),
        InputMessage(3, .move(CGPoint(x: 0.75, y: 0.75))),
        InputMessage(4, .up(.left, 2, CGPoint(x: 0.75, y: 0.75))),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func scrollPreservesDeltasAndPhasesInsideThePicture() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let position = CGPoint(x: 100, y: 60)
    let scrolls: [ScrollInput] = [
        ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 1),
        ScrollInput(deltaX: 0.375, deltaY: -6.25, scrollPhase: 2),
        ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 4),
        ScrollInput(deltaX: -0.125, deltaY: -3.125, momentumPhase: 1),
        ScrollInput(deltaX: 0, deltaY: -2, momentumPhase: 2),
        ScrollInput(deltaX: 0, deltaY: 0, momentumPhase: 3),
        ScrollInput(deltaX: -20, deltaY: 10),
    ]

    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    for scroll in scrolls {
        fixture.controller.mouse(.scroll(scroll), at: CGPoint(x: 25, y: 60), in: picture)
    }
    #expect(fixture.peer.inputSent.isEmpty)
    for scroll in scrolls {
        fixture.controller.mouse(.scroll(scroll), at: position, in: picture)
    }

    let point = CGPoint(x: 0.5, y: 0.5)
    let expected = [InputMessage(1, .move(point))] + scrolls.enumerated().map {
        InputMessage(UInt64($0.offset + 2), .scroll($0.element, at: point))
    }
    #expect(fixture.peer.inputSent == expected)
}

@Test(.timeLimit(.minutes(1))) @MainActor func scrollSendsTheLatestDragFirstEvenWhenTheMoveBufferIsFull() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let scroll = ScrollInput(deltaX: 0, deltaY: 10)
    let controller = fixture.controller
    let start = CGPoint(x: 40, y: 30)
    let scrollPosition = CGPoint(x: 100, y: 90)

    controller.mouse(.scroll(scroll), at: start, in: picture)
    controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    controller.mouse(.move, at: CGPoint(x: 55, y: 30), in: picture)
    controller.mouse(.move, at: CGPoint(x: 70, y: 60), in: picture)
    controller.displayFrame()
    #expect(fixture.peer.inputSent.count == 2)

    controller.mouse(.scroll(scroll), at: scrollPosition, in: picture)
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .scroll(scroll, at: CGPoint(x: 0, y: 0.25))),
        InputMessage(2, .down(.left, 1, CGPoint(x: 0, y: 0.25))),
        InputMessage(3, .move(CGPoint(x: 0.25, y: 0.5))),
        InputMessage(4, .scroll(scroll, at: CGPoint(x: 0.5, y: 0.75))),
    ])
    fixture.peer.hasInputBufferCapacity = true
    controller.displayFrame()
    #expect(fixture.peer.inputSent.count == 4)

    fixture.peer.acceptInput = false
    controller.mouse(.scroll(scroll), at: start, in: picture)
    fixture.peer.onInput?(.closed)
    fixture.peer.acceptInput = true
    controller.displayFrame()
    #expect(fixture.peer.inputSent.count == 4)
}

@Test(.timeLimit(.minutes(1))) @MainActor func middleAndSideButtonsForwardTheirPressDragAndRelease() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 200, height: 100)
    let start = CGPoint(x: 50, y: 50)
    let end = CGPoint(x: 100, y: 25)
    for button in [MouseButton.middle, .back, .forward] {
        controller.mouse(.down(button, 1), at: start, in: picture)
        controller.mouse(.drag, at: end, in: picture)
        // The release follows the press even outside the picture.
        controller.mouse(.up(button, 1), at: CGPoint(x: 300, y: 25), in: picture)
    }
    controller.displayFrame()
    #expect(fixture.peer.inputSent.map(\.action) == [MouseButton.middle, .back, .forward].flatMap { button in
        [InputMessage.Action.down(button, 1, CGPoint(x: 0.25, y: 0.5)), .move(CGPoint(x: 0.5, y: 0.25)),
         .up(button, 1, CGPoint(x: 1, y: 0.25))]
    })

    // A side button still held when input is released is covered by releaseAll.
    controller.mouse(.down(.back, 1), at: start, in: picture)
    controller.releaseInput()
    #expect(fixture.peer.inputSent.suffix(2).map(\.action) == [.down(.back, 1, CGPoint(x: 0.25, y: 0.5)), .releaseAll])
}

@Test(arguments: [
    (CGEventType.leftMouseDown, Int64(0), ControllerMouseEventCase?.some(.down(.left))),
    (.rightMouseUp, 1, .up(.right)),
    (.otherMouseDown, 2, .down(.middle)),
    (.otherMouseUp, 2, .up(.middle)),
    (.otherMouseDown, 3, .down(.back)),
    (.otherMouseUp, 4, .up(.forward)),
    (.otherMouseDown, 5, nil),
    (.otherMouseDown, 0, nil),
    (.mouseMoved, 0, nil),
])
@MainActor func appKitButtonEventsMapToTheirButton(
    type: CGEventType, number: Int64, expected: ControllerMouseEventCase?
) throws {
    let quartz = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                                      mouseButton: CGMouseButton(rawValue: UInt32(number)) ?? .center))
    quartz.setIntegerValueField(.mouseEventButtonNumber, value: number)
    quartz.setIntegerValueField(.mouseEventClickState, value: 1)
    let event = try #require(NSEvent(cgEvent: quartz))
    let mapped: ControllerMouseEventCase? = switch ControllerMouseEvent(buttonEvent: event) {
    case let .down(button, 1)?: .down(button)
    case let .up(button, 1)?: .up(button)
    case nil: nil
    default: .unexpected
    }
    #expect(mapped == expected)
}

enum ControllerMouseEventCase: Equatable, Sendable {
    case down(MouseButton), up(MouseButton), unexpected
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionControlsKeepClicksAndScrollLocalWithCaptureOn() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: true)
    let controller = fixture.controller
    #expect(controller.keyboardCaptureActive)
    let picture = CGRect(x: 0, y: 0, width: 200, height: 100)
    let toolbar = CGPoint(x: 100, y: 10)
    let video = CGPoint(x: 100, y: 50)
    for button in MouseButton.allCases {
        controller.mouse(.down(button, 1), at: toolbar, in: picture, blocksForwarding: true)
        controller.mouse(.up(button, 1), at: toolbar, in: picture, blocksForwarding: true)
    }
    controller.mouse(.move, at: toolbar, in: picture, blocksForwarding: true)
    controller.mouse(.scroll(.init(deltaX: 0, deltaY: 10)), at: toolbar, in: picture, blocksForwarding: true)
    controller.displayFrame()
    #expect(fixture.peer.inputSent.isEmpty)
    #expect(fixture.peer.pointerSent.isEmpty)

    controller.mouse(.down(.left, 1), at: video, in: picture)
    controller.mouse(.drag, at: toolbar, in: picture, blocksForwarding: true)
    controller.mouse(.up(.left, 1), at: toolbar, in: picture, blocksForwarding: true)
    controller.displayFrame()
    #expect(fixture.peer.inputSent.map(\.action) == [
        .down(.left, 1, CGPoint(x: 0.5, y: 0.5)),
        .up(.left, 1, CGPoint(x: 0.5, y: 0.1)),
    ])
    #expect(controller.keyboardCaptureActive)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func sessionScrollWheelSendsWholeGesturesToOneDestination(
    optionAtContact: Bool, pictureOverflows: Bool
) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let mouse = SessionMouseInput(controller: fixture.controller, frameAspectRatio: { 2 })
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
    let point = CGPoint(x: 0.5, y: 0.5)
    var localEvents: [NSEvent] = []

    func scroll(_ delta: Int32, phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase? = nil,
                option: Bool, allowsLocalPan: Bool? = nil, blocksForwarding: Bool = false) throws -> NSEvent {
        let quartz = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0))
        quartz.flags = option ? .maskAlternate : []
        quartz.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        quartz.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum?.rawValue ?? 0))
        let event = try #require(NSEvent(cgEvent: quartz))
        mouse.scrollWheel(event, at: CGPoint(x: 100, y: 50), in: bounds, focus: .focused,
                          blocksForwarding: blocksForwarding, allowsLocalPan: allowsLocalPan ?? pictureOverflows) {
            localEvents.append($0)
        }
        return event
    }

    let gesture = try [
        scroll(0, phase: .mayBegin, option: optionAtContact),
        scroll(1, phase: .began, option: !optionAtContact),
        scroll(3, phase: .changed, option: !optionAtContact),
        scroll(0, phase: .ended, option: !optionAtContact),
        scroll(2, momentum: .begin, option: !optionAtContact),
        scroll(4, momentum: .continuous, option: !optionAtContact),
        scroll(0, momentum: .end, option: !optionAtContact),
    ]
    let localWheel = try scroll(10, option: true, allowsLocalPan: true)
    _ = try scroll(15, option: true, allowsLocalPan: false)
    _ = try scroll(20, option: false)
    _ = try scroll(30, option: false, blocksForwarding: true)
    let pansLocally = optionAtContact && pictureOverflows
    let localGesture = pansLocally ? gesture : []
    #expect(localEvents.map(ObjectIdentifier.init) == (localGesture + [localWheel]).map(ObjectIdentifier.init))

    let hostGesture: [ScrollInput] = [
        .init(deltaX: 0, deltaY: 0, scrollPhase: CGScrollPhase.mayBegin.rawValue),
        .init(deltaX: 0, deltaY: 1, scrollPhase: CGScrollPhase.began.rawValue),
        .init(deltaX: 0, deltaY: 3, scrollPhase: CGScrollPhase.changed.rawValue),
        .init(deltaX: 0, deltaY: 0, scrollPhase: CGScrollPhase.ended.rawValue),
        .init(deltaX: 0, deltaY: 2, momentumPhase: CGMomentumScrollPhase.begin.rawValue),
        .init(deltaX: 0, deltaY: 4, momentumPhase: CGMomentumScrollPhase.continuous.rawValue),
        .init(deltaX: 0, deltaY: 0, momentumPhase: CGMomentumScrollPhase.end.rawValue),
    ]
    let expected = (pansLocally ? [] : hostGesture) + [
        .init(deltaX: 0, deltaY: 15),
        .init(deltaX: 0, deltaY: 20),
    ]
    #expect(fixture.peer.inputSent == expected.enumerated().map {
        InputMessage(UInt64($0.offset + 1), .scroll($0.element, at: point))
    })
}

@Test(.timeLimit(.minutes(1))) @MainActor func retriesOnlyTheRejectedBlackBarReleaseWithoutAFrame() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let position = CGPoint(x: 100, y: 60)
    let rightUp: InputMessage.Action = .up(.right, 1, CGPoint(x: 1, y: 0.5))
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    fixture.peer.rejectOnce = rightUp
    fixture.controller.mouse(.up(.right, 1), at: CGPoint(x: 181, y: 60), in: picture)

    #expect(await fixture.peer.waitForInput(rightUp) == InputMessage(3, rightUp))

    fixture.controller.mouse(.up(.left, 1), at: CGPoint(x: 181, y: 60), in: picture)
    #expect(fixture.peer.inputSent.map(\.action) == [
        .down(.left, 1, CGPoint(x: 0.5, y: 0.5)),
        .down(.right, 1, CGPoint(x: 0.5, y: 0.5)),
        rightUp,
        .up(.left, 1, CGPoint(x: 1, y: 0.5)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossRetriesReleaseAllAndChannelCloseDiscardsPendingInput() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 50, y: 50)
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    fixture.peer.rejectOnce = .releaseAll
    fixture.controller.releaseInput()
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))

    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.peer.onInput?(.closed)
    fixture.controller.displayFrame()
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    fixture.controller.releaseInput()
    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, CGPoint(x: 0.5, y: 0.5)), .releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func blackBarReleasePreservesTheLatestInPictureMove(rejectMove: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let down = InputMessage(1, .down(.left, 1, CGPoint(x: 0.5, y: 0.5)))
    let lastMove: InputMessage.Action = .move(CGPoint(x: 0.75, y: 0.25))

    fixture.controller.mouse(.down(.left, 1), at: CGPoint(x: 100, y: 60), in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.controller.mouse(.move, at: CGPoint(x: 110, y: 40), in: picture)
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == [down])
    fixture.controller.mouse(.move, at: CGPoint(x: 130, y: 30), in: picture)
    fixture.controller.mouse(.move, at: CGPoint(x: 185, y: 20), in: picture)
    if rejectMove {
        fixture.peer.hasInputBufferCapacity = true
        fixture.peer.rejectOnce = lastMove
    }
    fixture.controller.mouse(.up(.left, 1), at: CGPoint(x: 185, y: 30), in: picture)
    if rejectMove {
        #expect(fixture.peer.inputSent == [down])
        fixture.controller.displayFrame()
    }
    let up: InputMessage.Action = .up(.left, 1, CGPoint(x: 1, y: 0.25))
    let expected = [down, InputMessage(2, lastMove), InputMessage(3, up)]
    #expect(fixture.peer.inputSent == expected)
    fixture.peer.hasInputBufferCapacity = true
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == expected)
}

@MainActor private final class AnswerPeer: ControllerSessionPeer {
    let clipboardChannel = SessionTransferChannel()
    var transferChannel: (any TransferChannel)? { clipboardChannel }
    var onCursor: ((CursorShape) -> Void)?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    var beforeAnswer: (() async throws -> Void)?
    private var pathMonitor = ICEPathMonitor()
    var onPathChange: PeerPathHandler? {
        get { pathMonitor.onPathChange }
        set { pathMonitor.onPathChange = newValue }
    }
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    var isPointerChannelOpen = false
    var acceptPointer = true
    private(set) var pointerSent: [InputMessage] = []

    func sendPointer(_ message: InputMessage) -> Bool {
        guard isPointerChannelOpen, acceptPointer, !closed else { return false }
        pointerSent.append(message)
        return true
    }
    var hasInputBufferCapacity = true
    var report = PeerStatistics()
    var onReadStatistics: (() async -> PeerStatistics)?
    var acceptInput = true
    var rejectedAction: InputMessage.Action?
    var rejectOnce: InputMessage.Action?
    var forwardInput: ((InputMessage) -> Void)?
    private let inputMessages = AsyncStream.makeStream(of: InputMessage.self)
    private(set) var inputSent: [InputMessage] = []
    private(set) var inputAttempts: [InputMessage] = []

    func readStatistics() async -> PeerStatistics {
        if let onReadStatistics { return await onReadStatistics() }
        return report
    }

    func selectICEPair(_ local: ICECandidateType, _ remote: ICECandidateType) async {
        report = PeerStatistics(selectedCandidatePair: .init(
            localType: local, remoteType: remote, roundTripTimeSeconds: nil
        ))
        await pathMonitor.report(PeerPath(localCandidateType: local, remoteCandidateType: remote))
    }

    func simulateICEInterruption() async {
        await pathMonitor.refreshAfterDisconnection { await readStatistics().selectedCandidatePair }
    }

    /// The input sent before each session end notice.
    private(set) var sessionEndsSent: [[InputMessage.Action]] = []
    var afterSessionEnd: (() -> Void)?

    func sendSessionEnd() -> Bool {
        guard !closed else { return false }
        sessionEndsSent.append(inputSent.map(\.action))
        afterSessionEnd?()
        return true
    }

    func sendInput(_ message: InputMessage) -> Bool {
        inputAttempts.append(message)
        guard acceptInput, rejectedAction != message.action else { return false }
        if rejectOnce == message.action {
            rejectOnce = nil
            return false
        }
        inputSent.append(message)
        inputMessages.continuation.yield(message)
        forwardInput?(message)
        return true
    }

    func waitForInput(_ action: InputMessage.Action) async -> InputMessage? {
        let sent = inputMessages.stream
        // Reading on the main actor, where sendInput yields, keeps the wait off the cooperative thread pool.
        let reader = Task { () -> InputMessage? in
            for await message in sent where message.action == action { return message }
            return nil
        }
        // Only keeps missing input from hanging the test; a loaded machine can delay present input by seconds.
        let limit = Task {
            try await Task.sleep(for: .seconds(30))
            reader.cancel()
        }
        defer { limit.cancel() }
        return await reader.value
    }

    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .offer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String {
        steps.append("answer")
        try await beforeAnswer?()
        return "local-answer"
    }

    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {
        pathMonitor.close()
        pathMonitor = ICEPathMonitor()
        closed = true
        closure.continuation.finish()
    }
}

private let smallCursorPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNgYGD4zwAFYAYAEv8B/8j9TtUAAAAASUVORK5CYII=")

@Test(.timeLimit(.minutes(1))) @MainActor func controllerAppliesCachedCursorOnlyOverVideo() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let send = try #require(fixture.peer.onCursor)
    fixture.controller.setPointerOverVideo(true)
    send(CursorShape(hash: "unknown", hotSpotX: 0, hotSpotY: 0))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(false)
    let bitmap = try #require(smallCursorPNG)
    send(CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: bitmap))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(true)
    let first = try #require(fixture.controller.videoCursor)
    #expect(first.hotSpot == CGPoint(x: 0, y: 1))
    fixture.controller.setPointerOverVideo(false)
    send(CursorShape(hash: "arrow", hotSpotX: 1, hotSpotY: 0))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(true)
    let second = try #require(fixture.controller.videoCursor)
    #expect(second.image.tiffRepresentation == first.image.tiffRepresentation)
    #expect(second.hotSpot == CGPoint(x: 1, y: 0))
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    send(CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 0, image: bitmap))
    #expect(fixture.controller.videoCursor == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func largeCursorThenArrowApplyOnTheSameChannel() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.controller.setPointerOverVideo(true)
    let deliver = try #require(fixture.peer.onCursor)
    let largeImage = try largeCursorImage()
    let arrowImage = try #require(smallCursorPNG)
    let arrow = CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: arrowImage)
    let large = CursorShape(hash: "large", hotSpotX: 12, hotSpotY: 30, image: largeImage)
    #expect(try JSONEncoder().encode(large).count > 262_144)
    var queued: UInt64 = 0
    var drains = 0
    var channelOpen = true
    var receiver = CursorShapeReceiver()
    var received: [CursorShape] = []
    let inputEcho = Data(#"{"type":"inputEcho","eventID":4}"#.utf8)
    func transmit(_ frame: Data) -> Bool {
        guard channelOpen else { return false }
        guard frame.count <= 262_144, queued + UInt64(frame.count) <= 262_144 else {
            channelOpen = false
            return false
        }
        queued += UInt64(frame.count)
        Task { @MainActor in
            if drains == 0 { #expect(receiver.receive(inputEcho) == nil) }
            queued = 0
            drains += 1
        }
        if let shape = receiver.receive(frame) {
            received.append(shape)
            deliver(shape)
        }
        return true
    }

    // A write rejected mid-image leaves an incomplete transfer. A retry starts at offset zero.
    var writes = 0
    let interrupted = await large.send(bufferedAmount: { queued }) { frame in
        writes += 1
        return writes == 1 && transmit(frame)
    }
    #expect(!interrupted)
    #expect(fixture.controller.videoCursor == nil)

    #expect(await large.send(bufferedAmount: { queued }, write: transmit))
    #expect(drains > 0)
    let first = try #require(fixture.controller.videoCursor)
    #expect(first.image.size == NSSize(width: 256, height: 256))
    #expect(first.hotSpot == NSPoint(x: 12, y: 30))
    #expect(await arrow.send(bufferedAmount: { queued }, write: transmit))
    let second = try #require(fixture.controller.videoCursor)
    #expect(second.image.size == NSSize(width: 2, height: 2))
    #expect(second.hotSpot == NSPoint(x: 0, y: 1))
    #expect(received == [large, arrow])
    #expect(channelOpen)
}

/// DKS-272: someone changes the Mac mini's resolution during the session. The picture changes shape, and the
/// corners of the new picture still land on the corners of the host's new desktop.
@Test(.timeLimit(.minutes(1))) @MainActor func webRTCLoopbackClicksFollowTheHostsNewResolution() async throws {
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let video = WebRTCVideo()
    WebRTCSessionFactory.initializeWebRTC()
    let vp8Factory = RTCPeerConnectionFactory(
        encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
    )
    let controllerPeer = try WebRTCSessionFactory(factory: vp8Factory, video: video).makePeer(iceServers: [], codec: .h264)
    let hostPeer = try WebRTCSessionFactory(factory: vp8Factory).makePeer(iceServers: [], codec: .h264)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "controller", makePeer: { _, _ in controllerPeer },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap()
    )
    video.onPictureReadyChanged = { [weak controller] ready in controller?.setSessionPictureReady(ready) }
    var posted: [PostedMouseEvent] = []
    let capture = InputTestCapture(size: CGSize(width: 640, height: 480))
    let host = HostSessionEngine(
        capture: capture, access: GrantedHostPermissionAccess(), sleepWhileDisplaySwitches: { _ in },
        inject: {
            posted.append($0)
            return true
        },
        makePeer: { _, _ in hostPeer }, send: connection.deliver
    )
    connection.forward = { [weak host] message in
        try await host?.receive(message)
    }

    controller.connect(to: "loopback")
    try await connection.waitForRegistration()
    let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
    try await connection.deliver(SignalingMessage(.deviceList([device])))
    try #require(await controller.requestSession(with: device))
    let start = SignalingMessage(.sessionStarted(sessionID: "loopback", iceServers: []))
    try await connection.deliver(start)
    try await host.receive(start)
    try #require(await waitFor(loopbackHangLimit) { host.state == .direct && controller.state == .direct })

    func showPicture(width: Int, height: Int) async throws {
        let frame = try makeTestFrame(width: width, height: height)
        let ratio = CGFloat(width) / CGFloat(height)
        try #require(try await waitFor(loopbackHangLimit, interval: .milliseconds(33)) {
            if video.frameAspectRatio == ratio { return true }
            try capture.deliverFrame(frame)
            return false
        })
    }
    try await showPicture(width: 640, height: 480)
    let mouse = SessionMouseInput(controller: controller, frameAspectRatio: { video.frameAspectRatio })
    mouse.updateFocus(.focused)
    try #require(await waitFor(loopbackHangLimit) { controller.keyboardCaptureActive })

    // A 4:3 picture fills this view; the 16:9 one after the change leaves bars above and below it.
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    capture.changeDisplay(to: CGSize(width: 1280, height: 720))
    try #require(await waitFor(loopbackHangLimit) { capture.isCapturing && !host.isSwitchingDisplay })
    try await showPicture(width: 1280, height: 720)
    #expect(host.state == .direct)

    #expect(mouse.forward(.down(.left, 1), at: CGPoint(x: 1, y: 1), in: bounds, focus: .focused))
    let corners: [(view: CGPoint, host: CGPoint)] = [
        (CGPoint(x: 1, y: 76), CGPoint(x: 0, y: 0)), (CGPoint(x: 799, y: 76), CGPoint(x: 1279, y: 0)),
        (CGPoint(x: 1, y: 524), CGPoint(x: 0, y: 719)), (CGPoint(x: 799, y: 524), CGPoint(x: 1279, y: 719)),
    ]
    for corner in corners {
        #expect(mouse.forward(.down(.left, 1), at: corner.view, in: bounds, focus: .focused))
        #expect(mouse.forward(.up(.left, 1), at: corner.view, in: bounds, focus: .focused))
    }
    try #require(try await waitFor(loopbackHangLimit) { posted.count == 8 })
    // The click in the new black bar never reached the host.
    for (index, corner) in corners.enumerated() {
        for event in posted[(index * 2)...(index * 2 + 1)] {
            #expect(abs(event.point.x - corner.host.x) <= 2 && abs(event.point.y - corner.host.y) <= 2,
                    "\(event.point) is not the host's corner \(corner.host)")
        }
    }

    await controller.disconnect()
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func webRTCLoopbackInjectsHoverAndReliableDragWithoutMetal() async throws {
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let destination = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: destination) }
    let controllerLog = RollingDebugLog(directory: destination.appending(path: "controller"))
    let hostLog = RollingDebugLog(directory: destination.appending(path: "host"))
    let video = WebRTCVideo()
    // Use software VP8 so the test can send video frames in the developer sandbox.
    WebRTCSessionFactory.initializeWebRTC()
    let vp8Factory = RTCPeerConnectionFactory(
        encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
    )
    let controllerPeer = try WebRTCSessionFactory(factory: vp8Factory, video: video).makePeer(iceServers: [], codec: .h264)
    let hostPeer = try WebRTCSessionFactory(factory: vp8Factory).makePeer(iceServers: [], codec: .h264)
    let keyboard = FakeKeyboardTap()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "controller", makePeer: { _, _ in controllerPeer },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: keyboard,
        diagnosticDebugLog: controllerLog
    )
    video.onPictureReadyChanged = { [weak controller] ready in controller?.setSessionPictureReady(ready) }
    var posted: [PostedMouseEvent] = []
    let displaySize = CGSize(width: 640, height: 480)
    let capture = InputTestCapture(size: displaySize)
    let host = HostSessionEngine(
        capture: capture, access: GrantedHostPermissionAccess(), inject: {
            posted.append($0)
            return true
        },
        diagnosticDebugLog: hostLog, makePeer: { _, _ in hostPeer }, send: connection.deliver
    )
    connection.forward = { [weak host] message in
        try await host?.receive(message)
    }

    controller.connect(to: "loopback")
    try await connection.waitForRegistration()
    let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
    try await connection.deliver(SignalingMessage(.deviceList([device])))
    try #require(await controller.requestSession(with: device))
    let start = SignalingMessage(.sessionStarted(sessionID: "loopback", iceServers: []))
    try await connection.deliver(start)
    try await host.receive(start)

    try #require(await waitFor(loopbackHangLimit) { host.state == .direct && controller.state == .direct })
    try #require(await waitFor(loopbackHangLimit) { hostPeer.isPointerChannelOpen && controllerPeer.isPointerChannelOpen })
    var receivedHovers: [InputMessage] = []
    let receivePointer = try #require(hostPeer.onPointer)
    hostPeer.onPointer = { event in
        if case .message(let message) = event { receivedHovers.append(message) }
        receivePointer(event)
    }

    let mouse = SessionMouseInput(controller: controller, frameAspectRatio: { video.frameAspectRatio })
    // The native view can still have its pre-frame 16:9 bounds when 4:3 video arrives.
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 450)
    func click(at position: CGPoint = CGPoint(x: 250, y: 112.5), focus: SessionMouseInput.Focus, passesForwardingGuards: Bool) {
        #expect(mouse.forward(.down(.left, 1), at: position, in: bounds, focus: focus) == passesForwardingGuards)
        #expect(mouse.forward(.up(.left, 1), at: position, in: bounds, focus: focus) == passesForwardingGuards)
    }

    mouse.updateFocus(.focused)
    #expect(video.frameAspectRatio == nil)
    #expect(!controller.keyboardCaptureActive)
    click(focus: .focused, passesForwardingGuards: false)

    let frame = try makeTestFrame(width: 640, height: 480)
    _ = try await waitFor(loopbackHangLimit, interval: .milliseconds(33)) {
        if video.frameAspectRatio != nil { return true }
        try capture.deliverFrame(frame)
        return false
    }
    let expectedRatio: CGFloat = 4.0 / 3.0
    #expect(video.frameAspectRatio == expectedRatio)
    #expect(video.frameSize == CGSize(width: 640, height: 480))
    #expect(try await waitFor(loopbackHangLimit) { controller.keyboardCaptureActive })
    #expect(posted.isEmpty)
    #expect(controller.inputEchoRTT == nil)

    let entered = AsyncStream.makeStream(of: Bool.self)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let logReaderTimedOut = Mutex(false)
    let exporter = DiagnosticExporter(role: .controller, debugLog: controllerLog) { _, _ in
        entered.continuation.yield(!Thread.isMainThread)
        entered.continuation.finish()
        if release.wait(timeout: .now() + .seconds(12)) == .timedOut {
            logReaderTimedOut.withLock { $0 = true }
        }
        return .system([])
    }
    let output = AsyncStream.makeStream(of: Result<URL, any Error>.self)
    exporter.startExport(
        to: destination, version: "1.0", build: "1", sessionStatistics: controller.sessionDiagnosticsText,
        appStatus: [], serverAddress: "loopback"
    ) { result in
        output.continuation.yield(result)
        output.continuation.finish()
    }
    var readerStarted = entered.stream.makeAsyncIterator()
    try #require(await readerStarted.next() == true)

    click(focus: .windowNotKey, passesForwardingGuards: false)
    click(focus: .applicationInactive, passesForwardingGuards: false)
    click(at: CGPoint(x: 50, y: 112.5), focus: .focused, passesForwardingGuards: true)
    let hover = CGPoint(x: 325, y: 225)
    #expect(mouse.forward(.move, at: hover, in: bounds, focus: .focused))
    controller.displayFrame()
    try #require(try await waitFor(loopbackHangLimit) { !posted.isEmpty })
    #expect(controller.inputEchoRTT == nil)
    click(focus: .focused, passesForwardingGuards: true)

    #expect(mouse.forward(.down(.left, 1), at: CGPoint(x: 250, y: 112.5), in: bounds, focus: .focused))
    #expect(mouse.forward(.drag, at: hover, in: bounds, focus: .focused))
    #expect(mouse.forward(.up(.left, 1), at: hover, in: bounds, focus: .focused))
    try #require(try await waitFor(loopbackHangLimit) { posted.count >= 6 && controller.inputEchoRTT != nil })
    let sharedDisplayPoint = CGPoint(x: 160, y: 120)
    let hoverPoint = CGPoint(x: 240, y: 240)
    #expect(posted == [
        PostedMouseEvent(kind: .move, point: hoverPoint),
        PostedMouseEvent(kind: .down(.left), point: sharedDisplayPoint, clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: sharedDisplayPoint, clickCount: 1),
        PostedMouseEvent(kind: .down(.left), point: sharedDisplayPoint, clickCount: 1),
        PostedMouseEvent(kind: .drag(.left), point: hoverPoint, clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: hoverPoint, clickCount: 1),
    ])
    #expect(receivedHovers == [InputMessage(1, hoverAt: CGPoint(x: 0.375, y: 0.5), modifierFlags: [])])
    #expect(controller.inputEchoRTT != nil)

    let nextFrame = try makeTestFrame(width: 480, height: 640)
    try #require(try await waitFor(loopbackHangLimit, interval: .milliseconds(33)) {
        if video.frameAspectRatio == 0.75 { return true }
        try capture.deliverFrame(nextFrame)
        return false
    })
    let controllerMessages = String(decoding: try await controllerLog.snapshot(), as: UTF8.self)
    let hostMessages = String(decoding: try await hostLog.snapshot(), as: UTF8.self)
    #expect(controllerMessages.contains("sendInput type=mouseDown eventID="))
    #expect(hostMessages.contains("Received type=mouseDown eventID="))
    release.signal()
    var archiveOutput = output.stream.makeAsyncIterator()
    let archive = try #require(await archiveOutput.next()).get()
    #expect(!logReaderTimedOut.withLock { $0 })
    #expect(FileManager.default.fileExists(atPath: archive.path))

    await controller.disconnect()
    #expect(!controllerPeer.isPointerChannelOpen && !controllerPeer.hasInputBufferCapacity)
    #expect(video.frameAspectRatio == nil)
    #expect(!controller.keyboardCaptureActive)
    #expect(controller.inputEchoRTT == nil)
    click(focus: .focused, passesForwardingGuards: false)
    await host.close()
    #expect(!hostPeer.isPointerChannelOpen && !hostPeer.hasInputBufferCapacity)
    #expect(host.state == .disconnected(.peerEnded))
}

/// Only keeps a lost message from hanging the test. The real WebRTC loopback runs on its own threads and reports
/// to the main actor, so a loaded machine can delay each step by seconds; three waits stay inside the time limit.
/// Tests on fake adapters use it for the same reason: a loaded machine can starve the main actor and the
/// cooperative thread pool too, so a wait that must succeed relies on its condition, never on a short limit.
private let loopbackHangLimit: Duration = .seconds(15)

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func webRTCLoopbackEndsTheHostSessionWithoutSignaling(quits: Bool) async throws {
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    WebRTCSessionFactory.initializeWebRTC()
    let factory = RTCPeerConnectionFactory(
        encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
    )
    let controllerPeer = try WebRTCSessionFactory(factory: factory).makePeer(iceServers: [], codec: .h264)
    let hostPeer = try WebRTCSessionFactory(factory: factory).makePeer(iceServers: [], codec: .h264)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "controller", makePeer: { _, _ in controllerPeer },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap()
    )
    var signalingUp = true
    var keys: [Bool] = []
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(size: CGSize(width: 640, height: 480)), access: GrantedHostPermissionAccess(),
        injectKey: { keys.append($0.isDown); return true }, logSessionEnd: { logs.append($0) },
        makePeer: { _, _ in hostPeer }, send: { message in
            guard signalingUp else { throw CancellationError() }
            try await connection.deliver(message)
        }
    )
    connection.forward = { [weak host] message in
        guard signalingUp else { throw CancellationError() }
        try await host?.receive(message)
    }

    controller.connect(to: "loopback")
    try await connection.waitForRegistration()
    let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
    try await connection.deliver(SignalingMessage(.deviceList([device])))
    try #require(await controller.requestSession(with: device))
    let start = SignalingMessage(.sessionStarted(sessionID: "loopback", iceServers: []))
    try await connection.deliver(start)
    try await host.receive(start)
    // The input channel can open after ICE connects, and a shortcut sent before that is dropped.
    try #require(await waitFor(loopbackHangLimit) {
        host.state == .direct && controller.state == .direct && controller.canSendShortcuts
    })
    controller.sendShortcut(.spotlight)
    try #require(await waitFor(loopbackHangLimit) { keys == [true, true, false, false] })

    signalingUp = false
    if quits {
        _ = await controller.shutdown(afterLastWindowClosed: false)
        #expect(controller.state == .disconnected(.controllerDisconnected))
    } else {
        await controller.disconnect()
        #expect(controller.state == .disconnected(.peerEnded))
    }
    #expect(try await waitFor(loopbackHangLimit) { host.state == .disconnected(.peerEnded) })
    #expect(logs == ["Input channel end classification=normal reason=peerEnded"])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func webRTCLoopbackEndsTheControllerSessionWhenTheHostEndsItWithoutSignaling(quits: Bool) async throws {
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    WebRTCSessionFactory.initializeWebRTC()
    let factory = RTCPeerConnectionFactory(
        encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
    )
    let controllerPeer = try WebRTCSessionFactory(factory: factory).makePeer(iceServers: [], codec: .h264)
    let hostPeer = try WebRTCSessionFactory(factory: factory).makePeer(iceServers: [], codec: .h264)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "controller", makePeer: { _, _ in controllerPeer },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap()
    )
    var signalingUp = true
    // Never connected; it only ends the session the way quitting the host does.
    let hostSignaling = HostSignaling()
    let host = HostSessionEngine(
        capture: InputTestCapture(size: CGSize(width: 640, height: 480)), access: GrantedHostPermissionAccess(),
        makePeer: { _, _ in hostPeer }, send: { message in
            guard signalingUp else { throw CancellationError() }
            try await connection.deliver(message)
        }
    )
    connection.forward = { [weak host] message in
        guard signalingUp else { throw CancellationError() }
        try await host?.receive(message)
    }

    controller.connect(to: "loopback")
    try await connection.waitForRegistration()
    let device = Device(role: .host, name: "Mac mini", installationID: "host", online: true)
    try await connection.deliver(SignalingMessage(.deviceList([device])))
    try #require(await controller.requestSession(with: device))
    let start = SignalingMessage(.sessionStarted(sessionID: "loopback", iceServers: []))
    try await connection.deliver(start)
    try await host.receive(start)
    try #require(await waitFor(loopbackHangLimit) {
        host.state == .direct && controller.state == .direct && controller.canSendShortcuts
    })

    signalingUp = false
    if quits {
        await hostSignaling.shutdown(engine: host)
        #expect(host.state == .disconnected(.hostDisconnected))
    } else {
        await host.disconnect()
        #expect(host.state == .disconnected(.peerEnded))
    }
    let reason: DisconnectReason = quits ? .hostDisconnected : .hostEndedSession
    // An end on purpose does not start the 60-second reconnect.
    try #require(await waitFor(loopbackHangLimit) { !controller.state.active })
    #expect(controller.state == .disconnected(reason))
    #expect(controller.reconnectStartedAt == nil)
    await host.close()
}

private final class LoopbackVideoEncoderFactory: RTCDefaultVideoEncoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoEncoderVP8.supportedCodecs() }
}

private final class LoopbackVideoDecoderFactory: RTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { RTCVideoDecoderVP8.supportedCodecs() }
}

@Test(.timeLimit(.minutes(1))) @MainActor func videoKeepsPictureWhenTheSameTrackIsNegotiatedAgain() async throws {
    let video = WebRTCVideo()
    WebRTCSessionFactory.initializeWebRTC()
    let vp8Factory = RTCPeerConnectionFactory(
        encoderFactory: LoopbackVideoEncoderFactory(), decoderFactory: LoopbackVideoDecoderFactory()
    )
    // The session API takes the app's H.264 setting. The injected factory negotiates VP8.
    let host = try WebRTCSessionFactory(factory: vp8Factory).makePeer(iceServers: [], codec: .h264)
    let controller = try WebRTCSessionFactory(factory: vp8Factory, video: video).makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }

    let sink = try host.addSharedDisplayTrack(configuration: .lan)
    func negotiate() async throws {
        try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
        try await host.setRemoteDescription(controller.makeAnswer(), type: .answer)
    }
    try await negotiate()
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    defer { hostICE.cancel(); controllerICE.cancel() }

    func receivePicture(width: Int, height: Int, aspectRatio: CGFloat) async throws -> Bool {
        let frame = try makeTestFrame(width: width, height: height)
        return try await waitFor(loopbackHangLimit, interval: .milliseconds(33)) {
            if video.frameAspectRatio == aspectRatio { return true }
            sink.capture(frame, timestampNanoseconds: Int64(DispatchTime.now().uptimeNanoseconds))
            return false
        }
    }

    let initialRatio: CGFloat = 4.0 / 3.0
    try #require(await receivePicture(width: 640, height: 480, aspectRatio: initialRatio))

    // WebRTC returns a new Objective-C track wrapper when the adapter reads the receiver again.
    try await negotiate()
    #expect(video.frameAspectRatio == initialRatio)
    #expect(try await receivePicture(width: 480, height: 640, aspectRatio: 0.75))

    controller.close()
    #expect(video.frameAspectRatio == nil)
}

private func makeTestFrame(width: Int, height: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    return try #require(buffer)
}

@MainActor private func waitFor(
    _ timeout: Duration, interval: Duration = .milliseconds(10), until ready: () throws -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while try !ready() {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: interval)
    }
    return true
}

@Test(.timeLimit(.minutes(1))) @MainActor func mouseReleasesAndEchoesWhileLargeCursorIsBackpressured() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    controller.setPointerOverVideo(true)

    var receiver = InputChannelReceiver()
    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    var receivedCursor: CursorShape?
    let hostPeer = BufferedHostPeer { frame in
        switch receiver.receive(frame) {
        case .input(let message):
            fixture.peer.onInput?(.message(message))
            echoes.continuation.yield(message)
        case .cursor(let shape):
            receivedCursor = shape
            fixture.peer.onCursor?(shape)
        case .hostVideoDiagnostics(let sample):
            fixture.peer.onInput?(.hostVideoDiagnostics(sample))
        case .hostCaptureStatus(let status):
            fixture.peer.onInput?(.hostCaptureStatus(status))
        case .sessionVideo, .sessionEnd, nil: break
        }
    }
    fixture.peer.forwardInput = { [weak hostPeer] message in hostPeer?.onInput?(.message(message)) }
    let capture = InputTestCapture()
    var posted: [PostedMouseEvent.Kind] = []
    let host = HostSessionEngine(capture: capture, access: GrantedHostPermissionAccess(), inject: { event in
        posted.append(event.kind)
        return true
    }, cursorSource: capture, makePeer: { _, _ in hostPeer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let sample = try #require(capture.sample)
    let shape = CursorShape(hash: "large", hotSpotX: 12, hotSpotY: 30, image: try largeCursorImage())
    let sending = Task { await sample(shape) }
    defer { sending.cancel() }
    var backpressure = hostPeer.backpressure.stream.makeAsyncIterator()
    try #require(await backpressure.next() != nil)

    let picture = CGRect(x: 0, y: 0, width: 200, height: 100)
    let point = CGPoint(x: 100, y: 50)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.peer.rejectOnce = .up(.left, 1, CGPoint(x: 0.5, y: 0.5))
    controller.mouse(.up(.left, 1), at: point, in: picture)
    controller.mouse(.down(.right, 1), at: point, in: picture)
    controller.releaseInput()
    #expect(fixture.peer.inputSent.map(\.eventID) == [1, 2, 3, 4])
    var returned = echoes.stream.makeAsyncIterator()
    for input in fixture.peer.inputSent {
        #expect(await returned.next() == echo(for: input))
    }
    #expect(controller.inputEchoRTT != nil)
    #expect(posted == [.down(.left), .up(.left), .down(.right), .up(.right)])
    #expect(controller.videoCursor == nil)

    hostPeer.drain()
    await sending.value
    #expect(receivedCursor == shape)
    let cursor = try #require(controller.videoCursor)
    #expect(cursor.image.size == NSSize(width: 256, height: 256))
    #expect(cursor.hotSpot == NSPoint(x: 12, y: 30))
    await host.close()
}

private func largeCursorImage() throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 1024, bitsPerPixel: 32
    ))
    let pixels = try #require(bitmap.bitmapData)
    pixels.update(repeating: 255, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    return try #require(bitmap.tiffRepresentation(using: .none, factor: 1))
}

@Test(.timeLimit(.minutes(1))) @MainActor func echoBackpressureRecoveryAtCapacityPreservesInputOrderAndRTT() async throws {
    var now = ContinuousClock.now
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, now: { now })
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    let peer = BufferedHostPeer { frame in
        guard let message = try? JSONDecoder().decode(InputMessage.self, from: frame) else { return }
        fixture.peer.onInput?(.message(message))
        echoes.continuation.yield(message)
    }
    var writable = false
    var rejectedEchoes = 0
    peer.acceptsInput = {
        if !writable { rejectedEchoes += 1 }
        return writable
    }
    fixture.peer.forwardInput = { [weak peer] message in peer?.onInput?(.message(message)) }
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(),
        inject: { _ in
            writable = true
            return true
        }, injectKey: { _ in true }, makePeer: { _, _ in peer },
        send: { if $0.kind == .sessionEnded { echoes.continuation.finish() } }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    _ = keyboard.key("KeyA")
    now = now.advanced(by: .milliseconds(20))
    for _ in 2...255 { _ = keyboard.key("KeyA", repeatKey: true) }
    now = now.advanced(by: .milliseconds(20))
    fixture.controller.mouse(.down(.left, 1), at: .zero, in: CGRect(x: 0, y: 0, width: 100, height: 100))
    now = now.advanced(by: .milliseconds(60))
    #expect(fixture.controller.inputEchoRTT == nil)

    let timeout = Task {
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        echoes.continuation.finish()
    }
    defer { timeout.cancel() }
    var received: [InputMessage] = []
    for await echo in echoes.stream {
        received.append(echo)
        if echo.eventID == 256 { break }
    }
    #expect(rejectedEchoes > 0)
    #expect(received == (1...256).map { InputMessage(UInt64($0), .echo) })
    #expect(fixture.controller.inputEchoRTT?.average == .milliseconds(80))
    #expect(fixture.controller.inputEchoRTT?.maximum == .milliseconds(100))
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionClipboardTransferLifecycleKeepsInputIndependent() async throws {
    let controllerClipboard = SessionTestClipboard()
    let hostClipboard = SessionTestClipboard()
    let controllerClock = SessionTransferClock()
    let hostClock = SessionTransferClock()
    let keyboard = FakeKeyboardTap()
    var savedPreference: Bool?
    let fixture = try await ControllerFixture(
        keyboard: keyboard, renderIntervalSeconds: { 0.02 },
        clipboard: controllerClipboard, transferSleep: controllerClock.sleep,
        saveClipboardSyncPreference: { savedPreference = $0 }
    )
    defer { fixture.connection.finish() }
    let hostPeer = BufferedHostPeer { _ in }
    var postedKeys: [PostedKeyEvent] = []
    var postedMouse: [PostedMouseEvent] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(),
        inject: { postedMouse.append($0); return true }, injectKey: { postedKeys.append($0); return true },
        clipboard: hostClipboard,
        transferSleep: hostClock.sleep, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    let controller = fixture.controller
    let controllerChannel = fixture.peer.clipboardChannel
    let hostChannel = hostPeer.clipboardChannel
    try await fixture.startSession(openInput: true)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    fixture.peer.forwardInput = { [weak hostPeer] in hostPeer?.onInput?(.message($0)) }

    // Copy while the transfer channel is still connecting. An input open event must not start it.
    controllerClipboard.copy("连接前")
    controller.setSessionWindowFocused(true)
    #expect(controllerChannel.sent.isEmpty)
    #expect(controller.clipboardSyncStatus == .unavailable)

    hostChannel.open()
    controllerChannel.open()
    try #require(controllerChannel.controls().first?.enabled == true)
    #expect(controller.clipboardSyncStatus == .awaitingHost)
    controllerChannel.deliver(to: hostChannel)
    let initialAck = try #require(hostChannel.controls().first { $0.type == .ack })
    hostChannel.deliver(to: controllerChannel)
    #expect(controller.clipboardSyncStatus == .enabled)
    #expect(hostClipboard.text == nil)

    controller.setSessionWindowFocused(false)
    controllerClipboard.copy("切回窗口")
    controller.setSessionWindowFocused(true)
    #expect(controllerChannel.controls().contains { $0.type == .start })
    try await controllerChannel.waitForTransferEnd(ticking: controllerClock)
    controllerChannel.deliver(to: hostChannel)
    #expect(hostClipboard.text == "切回窗口")
    hostChannel.deliver(to: controllerChannel)

    controllerClipboard.copy("会话期间的本机变化")
    try await controllerChannel.waitForTransferEnd(ticking: controllerClock)
    controllerChannel.deliver(to: hostChannel)
    #expect(hostClipboard.text == "会话期间的本机变化")
    hostChannel.deliver(to: controllerChannel)

    hostClipboard.copy("主机轮询")
    try await hostChannel.waitForTransferEnd(ticking: hostClock)
    hostChannel.deliver(to: controllerChannel)
    #expect(controllerClipboard.text == "主机轮询")
    controllerChannel.deliver(to: hostChannel)

    controllerChannel.bufferedAmount = 512 * 1024
    let bufferedCopy: [ClipboardFormat: Data] = [
        .plainText: Data("等待缓冲回落".utf8),
        .png: Data(repeating: 0xA1, count: 256 * 1024),
    ]
    controllerClipboard.copy(bufferedCopy)
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(controllerChannel.sent.isEmpty)
    controller.setSessionPictureReady(true)
    let key: PhysicalKey = "KeyA"
    _ = keyboard.key(key)
    controller.mouse(.down(.left, 1), at: .zero, in: CGRect(x: 0, y: 0, width: 100, height: 100))
    #expect(fixture.peer.inputSent.contains { $0.action == .keyDown(key) })
    #expect(fixture.peer.inputSent.contains { $0.action == .down(.left, 1, .zero) })
    try #require(await waitFor(loopbackHangLimit) {
        postedKeys.contains { $0.code == "KeyA" && $0.isDown } &&
            postedMouse.contains { $0.kind == .down(.left) }
    })
    #expect(controllerChannel.sent.isEmpty)

    fixture.peer.onInput?(.hostVideoDiagnostics(.init(captureFramesPerSecond: 60, idleFrames: 0, networkInterface: .wifi)))
    let statistics = try #require(await controller.sampleStatistics())
    let diagnostics = statistics.diagnosticsText(inputEchoRTT: controller.inputEchoRTT)
    #expect(diagnostics.contains("主机网络接口：Wi-Fi"))
    #expect(diagnostics.contains("渲染一帧估算：\(20.formatted()) ms"))
    #expect(controllerChannel.sent.isEmpty)

    controller.setClipboardSyncEnabled(false)
    #expect(savedPreference == false)
    #expect(controller.clipboardSyncStatus == .awaitingHost)
    try #require(controllerChannel.controls().contains { $0.type == .clipboardSync && $0.enabled == false })
    // The ordered channel has queued the policy change but has not delivered it to the host.
    hostClipboard.copy("主机尚未收到关闭命令")
    try await hostChannel.waitForTransferEnd(ticking: hostClock)
    hostChannel.deliver(to: controllerChannel)
    #expect(controllerClipboard.firstItemContents == bufferedCopy)
    let staleAck = try JSONEncoder().encode(initialAck)
    controllerChannel.onTransfer?(.message(staleAck, isBinary: false))
    #expect(controller.clipboardSyncStatus == .awaitingHost)

    controllerChannel.bufferedAmount = 0
    controllerClipboard.copy("控制端等待主机确认时")
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(controllerChannel.sent.allSatisfy { !$0.isBinary })
    #expect(controllerChannel.controls().allSatisfy { $0.type == .clipboardSync })
    controllerChannel.deliver(to: hostChannel)
    #expect(controller.clipboardSyncStatus == .awaitingHost)
    hostChannel.deliver(to: controllerChannel)
    #expect(controller.clipboardSyncStatus == .disabled)
    controllerClipboard.copy("控制端关闭后")
    hostClipboard.copy("主机关闭后")
    let controllerChanges = controllerClipboard.changeCount
    let hostChanges = hostClipboard.changeCount
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    _ = try await waitFor(.milliseconds(40), interval: .milliseconds(2)) {
        controllerClock.tick()
        hostClock.tick()
        return !controllerChannel.sent.isEmpty || !hostChannel.sent.isEmpty
    }
    #expect(controllerChannel.sent.isEmpty)
    #expect(hostChannel.sent.isEmpty)
    #expect(controllerClipboard.changeCount == controllerChanges)
    #expect(hostClipboard.changeCount == hostChanges)

    controller.setClipboardSyncEnabled(true)
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    #expect(controller.clipboardSyncStatus == .enabled)
    #expect(controllerChannel.sent.isEmpty)
    #expect(hostChannel.sent.isEmpty)

    controllerChannel.close()
    hostChannel.close()
    #expect(controller.clipboardSyncStatus == .unavailable)
    controllerClipboard.copy("通道关闭后")
    controller.setSessionWindowFocused(false)
    controller.setSessionWindowFocused(true)
    #expect(controllerChannel.sent.isEmpty)
    #expect(hostChannel.sent.isEmpty)

    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    let receiveOnController = try #require(controllerChannel.onTransfer)
    let receiveOnHost = try #require(hostChannel.onTransfer)
    hostClipboard.copy("会话结束前排队的主机内容")
    controllerClipboard.copy("会话结束前排队的控制端内容")
    try await hostChannel.waitForTransferEnd(ticking: hostClock)
    try await controllerChannel.waitForTransferEnd(ticking: controllerClock)
    let queuedByHost = hostChannel.takeMessages()
    let queuedByController = controllerChannel.takeMessages()

    let ended = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
    try await fixture.connection.deliver(ended)
    #expect(controller.clipboardSyncStatus == .unavailable)
    var readFinalStatistics = false
    hostPeer.beforeFinalStatistics = {
        readFinalStatistics = true
        #expect(hostChannel.onTransfer == nil)
        queuedByController.forEach(receiveOnHost)
        #expect(hostClipboard.text == "会话结束前排队的主机内容")
        #expect(hostChannel.sent.isEmpty)
    }
    await host.close()
    #expect(readFinalStatistics)
    queuedByHost.forEach(receiveOnController)
    queuedByController.forEach(receiveOnHost)
    controllerClock.tick()
    hostClock.tick()
    await Task.yield()
    #expect(controllerClipboard.text == "会话结束前排队的控制端内容")
    #expect(hostClipboard.text == "会话结束前排队的主机内容")
    #expect(controllerChannel.sent.isEmpty)
    #expect(hostChannel.sent.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func droppingAFileStartsOneExplicitFileTransfer() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sample = directory.appendingPathComponent("sample.txt")
    try Data("drop".utf8).write(to: sample)
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()

    try #require(fixture.controller.beginFileDrag())
    #expect(!channel.controls().contains { $0.type == .fileStart })
    try #require(fixture.controller.dropFiles([sample]))
    #expect(!fixture.controller.dropFiles([sample]))
    try #require(await waitFor(loopbackHangLimit) { channel.sent.contains { $0.isBinary } })
    let start = try #require(channel.controls().first(where: { $0.type == .fileStart }))
    #expect(start.byteCount == 4)
    #expect(start.destination == .finder)
    #expect(start.revision == nil)
    #expect(channel.controls().filter { $0.type == .fileStart }.count == 1)
    #expect(fixture.controller.transferPresentation.activeFiles.first?.id == start.transferID)
}

@Test(.timeLimit(.minutes(1))) @MainActor func fileDropFinishesWithClipboardSyncOff() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sample = directory.appendingPathComponent("sample.txt")
    try Data("drop".utf8).write(to: sample)
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files, clipboardSyncEnabled: false)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    try #require(controller.clipboardSyncStatus == .disabled)
    channel.bufferedAmount = 512 * 1024

    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([sample]))
    try #require(await waitFor(loopbackHangLimit) { !controller.transferPresentation.activeFiles.isEmpty })
    let id = try #require(controller.transferPresentation.activeFiles.first?.id)
    controller.setClipboardSyncEnabled(true)
    try channel.acknowledgeClipboardPolicy()
    controller.setClipboardSyncEnabled(false)
    try channel.acknowledgeClipboardPolicy()
    #expect(controller.transferPresentation.activeFiles.map(\.id) == [id])
    #expect(!channel.controls().contains { $0.type == .fileStart })

    channel.bufferedAmount = 0
    try #require(await waitFor(loopbackHangLimit) { channel.sent.contains { $0.isBinary } })
    try channel.receive(TransferControl(.fileProgress, id: id, nextSequence: 1))
    try #require(await waitFor(loopbackHangLimit) {
        channel.controls().contains { $0.type == .fileEnd && $0.transferID == id }
    })
    try channel.receive(TransferControl(.fileAck, id: id))
    #expect(controller.transferPresentation.activeFiles.isEmpty)
    #expect(controller.clipboardSyncStatus == .disabled)
}

@Test(.timeLimit(.minutes(1))) @MainActor func acceptedFileDropWaitsForAnActiveClipboardFile() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let copied = directory.appendingPathComponent("copied.txt")
    let dropped = directory.appendingPathComponent("dropped.txt")
    try Data([1]).write(to: copied)
    try Data([2, 3]).write(to: dropped)

    let clipboard = SessionTestClipboard()
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: clipboard, fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    clipboard.copy([.fileURL: Data(copied.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) { channel.sent.contains { $0.isBinary } })
    let copy = try #require(channel.controls().last)
    try #require(copy.type == .fileStart && copy.revision != nil)

    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([dropped]))
    // Withhold the copy's disk credit while the accepted drop has time to prepare.
    _ = try await waitFor(.milliseconds(500)) { channel.controls().count > 2 }
    try #require(channel.controls().map(\.type) == [.clipboardSync, .fileStart])

    try channel.receive(TransferControl(.fileProgress, id: copy.transferID, nextSequence: 1))
    try #require(await waitFor(loopbackHangLimit) {
        channel.controls().contains { $0.type == .fileEnd && $0.transferID == copy.transferID }
    })
    #expect(channel.controls().map(\.type) == [.clipboardSync, .fileStart, .fileEnd])
    try channel.receive(TransferControl(.fileAck, id: copy.transferID))
    try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.destination == .finder } })
    #expect(channel.controls().map(\.type) == [.clipboardSync, .fileStart, .fileEnd, .fileStart])
    #expect(channel.controls().last?.byteCount == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func acceptedFileDropWaitsForClipboardFileConfirmation(approve: Bool) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let copied = directory.appendingPathComponent("large.bin")
    let dropped = directory.appendingPathComponent("dropped.txt")
    let copySize = 2 * 1024 * 1024 * 1024 + 1
    try writeSparseFile(at: copied, byteCount: copySize)
    try Data([1]).write(to: dropped)

    let (decisions, decision) = AsyncStream<Bool>.makeStream()
    defer { decision.finish() }
    var confirmation: LargeFileConfirmation?
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller)) {
        confirmation = $0
        var iterator = decisions.makeAsyncIterator()
        return await iterator.next() ?? false
    }
    let clipboard = SessionTestClipboard()
    let fixture = try await ControllerFixture(clipboard: clipboard, fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    clipboard.copy([.fileURL: Data(copied.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) { confirmation?.byteCount == copySize })

    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([dropped]))
    _ = try await waitFor(.milliseconds(500)) { channel.controls().count > 1 }
    try #require(channel.controls().map(\.type) == [.clipboardSync])
    decision.yield(approve)

    if approve {
        try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.type == .fileStart } })
        let copy = try #require(channel.controls().last)
        try #require(copy.revision != nil && copy.byteCount == copySize)
        controller.cancelFileTransfer(copy.transferID)
    }
    try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.destination == .finder } })
    let expected: [TransferControl.Kind] = approve
        ? [.clipboardSync, .fileStart, .fileCancel, .fileStart]
        : [.clipboardSync, .fileStart]
    #expect(channel.controls().map(\.type) == expected)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func queuedDropFollowsTheClipboardPolicyThatRetiresThePreviousCopy(copySentEnd: Bool) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sample = directory.appendingPathComponent("sample.txt")
    try Data([1]).write(to: sample)

    let clipboard = SessionTestClipboard()
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: clipboard, fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    let initialPolicy = try #require(channel.controls().first)
    try channel.receive(TransferControl(.ack, id: initialPolicy.transferID))
    clipboard.copy([.fileURL: Data(sample.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) { channel.sent.contains { $0.isBinary } })
    let copy = try #require(channel.controls().first(where: { $0.type == .fileStart }))
    if copySentEnd {
        try channel.receive(TransferControl(.fileProgress, id: copy.transferID, nextSequence: 1))
        try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.type == .fileEnd } })
    }

    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([sample]))
    _ = channel.takeMessages()
    channel.rejectedControl = .clipboardSync
    controller.setClipboardSyncEnabled(false)
    _ = try await waitFor(.milliseconds(500)) { channel.controls().contains { $0.destination == .finder } }
    try #require(channel.controls().isEmpty)

    channel.rejectedControl = nil
    try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.type == .clipboardSync } })
    try channel.receive(TransferControl(.ack, id: initialPolicy.transferID))
    controller.setSessionWindowFocused(true)
    _ = try await waitFor(.milliseconds(500)) { channel.controls().contains { $0.destination == .finder } }
    #expect(channel.controls().map(\.type) == [.clipboardSync])
    let newPolicy = try #require(channel.controls().first(where: { $0.type == .clipboardSync }))
    try channel.receive(TransferControl(.ack, id: newPolicy.transferID))
    try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.destination == .finder } })
    #expect(channel.controls().map(\.type) == [.clipboardSync, .fileStart])
}

@Test(.timeLimit(.minutes(1))) @MainActor func replacementCopyFinishesBeforeQueuedFileDrops() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let firstCopy = directory.appendingPathComponent("first-copy.txt")
    let replacement = directory.appendingPathComponent("replacement.bin")
    let firstDrop = directory.appendingPathComponent("first-drop.txt")
    let secondDrop = directory.appendingPathComponent("second-drop.txt")
    try Data([1]).write(to: firstCopy)
    let replacementSize = 2 * 1024 * 1024 * 1024 + 1
    try writeSparseFile(at: replacement, byteCount: replacementSize)
    try Data([2, 3]).write(to: firstDrop)
    try Data([4, 5, 6]).write(to: secondDrop)

    let (decisions, decision) = AsyncStream<Bool>.makeStream()
    defer { decision.finish() }
    var confirmation: LargeFileConfirmation?
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller)) {
        confirmation = $0
        var iterator = decisions.makeAsyncIterator()
        return await iterator.next() ?? false
    }
    let clipboard = SessionTestClipboard()
    let clock = SessionTransferClock()
    let fixture = try await ControllerFixture(clipboard: clipboard, fileTransfers: files, transferSleep: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()

    clipboard.copy([.fileURL: Data(firstCopy.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) {
        clock.tick()
        return channel.sent.contains { $0.isBinary }
    })
    let original = try #require(channel.controls().last)
    try #require(original.type == .fileStart && original.revision != nil && original.byteCount == 1)
    _ = channel.takeChunks()

    clipboard.copy([.fileURL: Data(replacement.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) {
        clock.tick()
        return confirmation?.byteCount == replacementSize
    })
    for file in [firstDrop, secondDrop] {
        try #require(controller.beginFileDrag())
        try #require(controller.dropFiles([file]))
    }
    #expect(channel.controls().map(\.type) == [.clipboardSync, .fileStart])
    decision.yield(true)

    func awaitStart(byteCount: Int, destination: TransferControl.FileDestination?) async throws -> TransferControl {
        try #require(await waitFor(loopbackHangLimit) {
            clock.tick()
            return channel.controls().contains { $0.type == .fileStart && $0.byteCount == byteCount }
        })
        let start = try #require(channel.controls().last { $0.type == .fileStart && $0.byteCount == byteCount })
        #expect(start.destination == destination)
        return start
    }

    let copied = try await awaitStart(byteCount: replacementSize, destination: nil)
    #expect(copied.revision != nil)
    // Hold B's disk credit while both drops have a chance to start incorrectly.
    _ = try await waitFor(.milliseconds(500)) {
        clock.tick()
        return channel.controls().contains { $0.byteCount == 3 }
    }
    let beforeCredit = channel.controls()
    #expect(beforeCredit.filter { $0.type == .fileCancel }.map(\.transferID) == [original.transferID])
    try #require(beforeCredit.map(\.type) == [.clipboardSync, .fileStart, .fileCancel, .fileStart])
    try await channel.finishFileTransfer(copied, ticking: clock)

    let dropped = try await awaitStart(byteCount: 2, destination: .finder)
    // Keep the second drop queued while the first waits for disk credit.
    _ = try await waitFor(.milliseconds(100)) {
        clock.tick()
        return channel.controls().contains { $0.byteCount == 3 }
    }
    #expect(!channel.controls().contains { $0.byteCount == 3 })
    try await channel.finishFileTransfer(dropped, ticking: clock)
    let last = try await awaitStart(byteCount: 3, destination: .finder)
    try await channel.finishFileTransfer(last, ticking: clock)

    let controls = channel.controls()
    #expect(controls.filter { $0.type == .fileCancel }.map(\.transferID) == [original.transferID])
    #expect(controls.map(\.type) == [
        .clipboardSync, .fileStart, .fileCancel, .fileStart, .fileEnd, .fileStart, .fileEnd, .fileStart, .fileEnd,
    ])
    #expect(controls.filter { $0.type == .fileEnd }.map(\.transferID) == [
        copied.transferID, dropped.transferID, last.transferID,
    ])
    #expect(controller.transferPresentation.activeFiles.isEmpty)
}

private func makeFileTransferTestDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: #filePath)
        .appending(path: "../../../../../.cache/file-transfer-tests/\(UUID())")
        .standardizedFileURL
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func writeSparseFile(at url: URL, byteCount: Int) throws {
    try Data().write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(byteCount))
}


@Test(.timeLimit(.minutes(1))) @MainActor func laterSelectionsWaitForAnAcceptedFileDrop() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first.txt")
    let second = directory.appendingPathComponent("second.txt")
    let copied = directory.appendingPathComponent("copied.txt")
    try Data([1]).write(to: first)
    try Data([2, 3]).write(to: second)
    try Data([4, 5, 6]).write(to: copied)

    let clipboard = SessionTestClipboard()
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: clipboard, fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    func finishTransfer(_ id: UUID) async throws {
        try #require(await waitFor(loopbackHangLimit) {
            channel.sent.contains { data, isBinary in isBinary && TransferChunk(packet: data)?.id == id }
        })
        try channel.receive(TransferControl(.fileProgress, id: id, nextSequence: 1))
        try #require(await waitFor(loopbackHangLimit) {
            channel.controls().contains { $0.type == .fileEnd && $0.transferID == id }
        })
        try channel.receive(TransferControl(.fileAck, id: id))
    }
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    channel.bufferedAmount = 512 * 1024

    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([first]))
    try #require(await waitFor(loopbackHangLimit) { !controller.transferPresentation.activeFiles.isEmpty })
    let firstID = try #require(controller.transferPresentation.activeFiles.first?.id)
    clipboard.copy([.fileURL: Data(copied.absoluteString.utf8)])
    controller.setSessionWindowFocused(true)
    #expect(controller.transferPresentation.activeFiles.map(\.id) == [firstID])
    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([second]))
    #expect(controller.transferPresentation.activeFiles.map(\.id) == [firstID])

    channel.bufferedAmount = 0
    try await finishTransfer(firstID)
    try #require(await waitFor(loopbackHangLimit) {
        channel.controls().filter { $0.type == .fileStart }.count == 2
    })
    let secondStart = try #require(channel.controls().last(where: { $0.type == .fileStart }))
    try await finishTransfer(secondStart.transferID)
    try #require(await waitFor(loopbackHangLimit) {
        channel.controls().filter { $0.type == .fileStart }.count == 3
    })
    let starts = channel.controls().filter { $0.type == .fileStart }
    #expect(starts.map(\.destination) == [.finder, .finder, nil])
    #expect(starts.map(\.byteCount) == [1, 2, 3])
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func hostRevealsPublishedDropRootsOnce(clipboardSyncEnabled: Bool) async throws {
    let directory = try makeFileTransferTestDirectory()
    let source = directory.appendingPathComponent("source", isDirectory: true)
    let receiving = directory.appendingPathComponent("receiving", isDirectory: true)
    let folder = source.appendingPathComponent("资料", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: receiving, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = source.appendingPathComponent("note.txt")
    let second = source.appendingPathComponent("empty.txt")
    let existing = receiving.appendingPathComponent("note.txt")
    try Data([1]).write(to: first)
    try Data().write(to: second)
    try Data([2]).write(to: folder.appendingPathComponent("nested.txt"))
    try Data([3]).write(to: existing)

    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: receiving, owner: .host))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files,
                                              clipboardSyncEnabled: clipboardSyncEnabled)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let peer = BufferedHostPeer { _ in }
    let clipboard = SessionTestClipboard()
    clipboard.copy("主机原有剪贴板")
    var reveals: [[URL]] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: { _ in true },
        clipboard: clipboard, fileTransfers: files, revealDroppedFiles: { reveals.append($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let sender = fixture.peer.clipboardChannel
    let receiver = peer.clipboardChannel
    receiver.open()
    sender.open()
    sender.deliver(to: receiver)
    receiver.deliver(to: sender)
    try #require(fixture.controller.clipboardSyncStatus == (clipboardSyncEnabled ? .enabled : .disabled))

    try #require(fixture.controller.beginFileDrag())
    try #require(fixture.controller.dropFiles([first, second, folder]))
    try #require(await waitFor(loopbackHangLimit) { sender.sent.contains { $0.isBinary } })
    sender.deliver(to: receiver)
    #expect(reveals.isEmpty)
    var end: TransferControl?
    try #require(await waitFor(loopbackHangLimit) {
        end = sender.controls().first(where: { $0.type == .fileEnd }) ?? end
        sender.deliver(to: receiver)
        receiver.deliver(to: sender)
        return reveals.count == 1 && fixture.controller.transferPresentation.activeFiles.isEmpty
    })

    let urls = try #require(reveals.first)
    try #require(urls.count == 3)
    #expect(urls.map(\.lastPathComponent) == ["note (2).txt", "empty.txt", "资料"])
    #expect(urls.allSatisfy { $0.deletingLastPathComponent().path == receiving.path })
    #expect(try Data(contentsOf: urls[0]) == Data([1]))
    #expect(try Data(contentsOf: urls[1]).isEmpty)
    #expect(try Data(contentsOf: urls[2].appendingPathComponent("nested.txt")) == Data([2]))
    #expect(try Data(contentsOf: existing) == Data([3]))
    #expect(clipboard.text == "主机原有剪贴板")
    try receiver.receive(#require(end))
    #expect(reveals.count == 1)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func cancelledFileDragKeepsMouseAndEscapeLocal(hasPointer: Bool) async throws {
    let directory = URL(fileURLWithPath: #filePath)
        .appending(path: "../../../../../.cache/file-transfer-tests/\(UUID())")
        .standardizedFileURL
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(hasPointer: hasPointer)
    let controller = fixture.controller
    try #require(controller.keyboardCaptureActive)
    let channel = fixture.peer.clipboardChannel
    channel.open()
    _ = channel.takeMessages()
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let point = CGPoint(x: 50, y: 50)

    controller.mouse(.move, at: point, in: picture)
    try #require(controller.beginFileDrag())
    #expect(controller.isFileDragTargeted)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    controller.mouse(.move, at: point, in: picture)
    controller.mouse(.drag, at: point, in: picture)
    controller.mouse(.up(.left, 1), at: point, in: picture)
    controller.displayFrame()
    #expect(!keyboard.key("Escape"))
    #expect(fixture.peer.inputAttempts.isEmpty)
    #expect(fixture.peer.pointerSent.isEmpty)
    controller.cancelFileDrag()
    #expect(!controller.isFileDragTargeted)
    #expect(!controller.dropFiles([URL(fileURLWithPath: #filePath)]))
    #expect(channel.controls().isEmpty)

    controller.mouse(.move, at: point, in: picture)
    controller.displayFrame()
    #expect((fixture.peer.inputSent + fixture.peer.pointerSent).map(\.action) == [.move(CGPoint(x: 0.5, y: 0.5))])

    try #require(controller.beginFileDrag())
    channel.close()
    #expect(!controller.isFileDragTargeted)
    channel.open()
    #expect(!controller.dropFiles([URL(fileURLWithPath: #filePath)]))
}

@Test(.timeLimit(.minutes(1)))
@MainActor func targetedFileDragUpdatesCopyAvailabilityWithoutLeavingTheWindow() async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("sample.bin")
    try Data([1]).write(to: source)
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    _ = channel.takeMessages()

    try #require(controller.beginFileDrag(allowsCopy: false))
    #expect(controller.fileDrag == .copyUnavailable)
    #expect(controller.updateFileDrag(allowsCopy: true))
    #expect(controller.fileDrag == .copy)
    #expect(!controller.updateFileDrag(allowsCopy: false))
    #expect(controller.fileDrag == .copyUnavailable)
    #expect(controller.isFileDragTargeted)
    #expect(!controller.dropFiles([source]))
    #expect(controller.fileDrag == nil)
    #expect(!controller.updateFileDrag(allowsCopy: true))
    #expect(channel.controls().isEmpty)

    try #require(controller.beginFileDrag(allowsCopy: false))
    #expect(controller.updateFileDrag(allowsCopy: true))
    #expect(controller.dropFiles([source]))
    #expect(controller.fileDrag == nil)
    try #require(await waitFor(loopbackHangLimit) { channel.controls().contains { $0.destination == .finder } })
}

@Test(.timeLimit(.minutes(1)), arguments: [DisconnectReason.peerEnded, .hostDisconnected, .hostUpdating], [false, true])
@MainActor func hostEndingSessionReportsUnfinishedFileTransfers(
    reason: DisconnectReason, transferChannelClosesFirst: Bool
) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("sample.txt")
    let second = directory.appendingPathComponent("another.txt")
    try Data([1]).write(to: source)
    try Data([2]).write(to: second)
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([source, second]))
    let incomingCount = reason == .hostDisconnected ? nil : 3
    let manifest = Data("""
        [{"root":0,"path":["one.txt"],"byteCount":1},
         {"root":1,"path":["two.txt"],"byteCount":1},
         {"root":2,"path":["three.txt"],"byteCount":1}]
        """.utf8)
    let incomingID = UUID()
    try channel.receive(TransferControl(.fileStart, id: incomingID, byteCount: 3, manifestByteCount: manifest.count,
                                        itemCount: incomingCount, revision: 1))
    try #require(await waitFor(loopbackHangLimit) { controller.transferPresentation.activeFiles.count == 2 })
    let sentStart = try #require(channel.controls().first { $0.type == .fileStart })
    #expect(sentStart.itemCount == 2)
    try #require(controller.beginFileDrag())
    try #require(controller.dropFiles([source, second]))
    let receivesLegacyManifest = incomingCount == nil && !transferChannelClosesFirst
    if receivesLegacyManifest {
        let chunk = TransferChunk(kind: .file, id: incomingID, sequence: 0, payload: manifest + Data([1, 2, 3]))
        channel.onTransfer?(.message(chunk.encode(), isBinary: true))
        try #require(await waitFor(loopbackHangLimit) {
            channel.controls().contains { $0.type == .fileProgress && $0.transferID == incomingID }
        })
    }

    let endReason: DisconnectReason = reason == .peerEnded ? .hostEndedSession : reason
    let endMessage = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: endReason))
    if transferChannelClosesFirst {
        channel.close()
        channel.close()
        try await fixture.connection.deliver(endMessage)
    } else {
        fixture.peer.onInput?(.sessionEnded(reason))
    }
    let screen = try #require(controller.sessionEndScreen)
    #expect(screen.title == SessionState.disconnected(endReason).label)
    let expected = if incomingCount == nil && !receivesLegacyManifest {
        "有 4 个文件或文件夹和 1 批文件没有传完，请重新发送。"
    } else {
        "有 7 个文件或文件夹没有传完，请重新发送。"
    }
    #expect(screen.detail == expected)
    #expect(controller.transferPresentation.activeFiles.isEmpty)

    try await fixture.connection.deliver(endMessage)
    #expect(controller.sessionEndScreen == screen)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func controllerDisconnectingDoesNotReportUnfinishedFileTransfers(transferChannelClosesFirst: Bool) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    let channel = fixture.peer.clipboardChannel
    channel.open()
    try channel.acknowledgeClipboardPolicy()
    try channel.receive(TransferControl(.fileStart, id: UUID(), byteCount: 1, manifestByteCount: 64, revision: 1))
    try #require(controller.transferPresentation.activeFiles.count == 1)
    if transferChannelClosesFirst { channel.close() }

    await controller.disconnect()
    let screen = try #require(controller.sessionEndScreen)
    #expect(screen.title == "你断开了会话")
    #expect(screen.detail == nil)
    #expect(controller.transferPresentation.activeFiles.isEmpty)
}

private enum FileTransferReconnectOutcome: CaseIterable {
    case inputBeforePicture, pictureBeforeInput, hostEndsBeforePicture, controllerQuitsBeforePicture
}

@Test(.timeLimit(.minutes(1)), arguments: FileTransferReconnectOutcome.allCases)
@MainActor private func fileTransferPresentationFollowsTheReplacementSession(
    _ outcome: FileTransferReconnectOutcome
) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("sample.txt")
    try Data([1]).write(to: source)
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap(),
        now: { clock.now }, sleepUntil: clock.sleep, clipboard: SessionTestClipboard(), fileTransfers: files
    )
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    original.onInput?(.opened)
    original.clipboardChannel.open()
    try original.clipboardChannel.acknowledgeClipboardPolicy()
    try original.clipboardChannel.receive(
        TransferControl(.fileStart, id: UUID(), byteCount: 1, manifestByteCount: 64, itemCount: 1, revision: 1)
    )
    try #require(controller.transferPresentation.activeFiles.count == 1)
    try #require(controller.beginFileDrag())

    await original.onPathChange?(.failed)
    #expect(controller.state == .reconnecting)
    #expect(!controller.isFileDragTargeted)

    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    await replacement.onPathChange?(.direct)
    if outcome == .pictureBeforeInput { controller.setSessionPictureReady(true) }
    replacement.onInput?(.opened)

    switch outcome {
    case .inputBeforePicture, .pictureBeforeInput:
        controller.setSessionPictureReady(true)
        replacement.clipboardChannel.open()
        #expect(controller.state == .direct)
        #expect(!controller.dropFiles([source]))
        #expect(controller.beginFileDrag())
        replacement.onInput?(.sessionEnded(.peerEnded))
        #expect(controller.sessionEndScreen?.detail == nil)
    case .hostEndsBeforePicture:
        replacement.onInput?(.sessionEnded(.peerEnded))
        #expect(controller.sessionEndScreen?.detail == "有 1 个文件或文件夹没有传完，请重新发送。")
    case .controllerQuitsBeforePicture:
        let shutdown = Task { await controller.shutdown(afterLastWindowClosed: false) }
        defer { shutdown.cancel() }
        try #require(await waitFor(loopbackHangLimit) { !replacement.sessionEndsSent.isEmpty })
        let screen = try #require(controller.sessionEndScreen)
        #expect(screen.detail == nil)
        replacement.onInput?(.closed)
        _ = await shutdown.value
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false], [false, true])
@MainActor func fileCopyKeepsSessionInputIndependentAndDisconnectClearsItsPresentation(
    fromHost: Bool, networkInterrupted: Bool
) async throws {
    let directory = URL(fileURLWithPath: #filePath)
        .appending(path: "../../../../../.cache/file-transfer-tests/\(UUID())")
        .standardizedFileURL
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sample = directory.appendingPathComponent("sample.bin")
    try Data(repeating: 7, count: 1024 * 1024).write(to: sample)
    let files = FileTransferConfiguration(
        receivingFolder: LocalReceivingFolder(
            directory: directory.appendingPathComponent("receiving-folder", isDirectory: true), owner: .controller
        )
    )
    let controllerClipboard = SessionTestClipboard()
    let hostClipboard = SessionTestClipboard()
    let controllerClock = SessionTransferClock()
    let hostClock = SessionTransferClock()
    let reconnectClock = ReconnectClock()
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(
        keyboard: keyboard, now: { reconnectClock.now }, sleepUntil: reconnectClock.sleep,
        clipboard: controllerClipboard, fileTransfers: files, transferSleep: controllerClock.sleep
    )
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    let hostPeer = BufferedHostPeer { _ in }
    var postedKeys: [PostedKeyEvent] = []
    var postedMouse: [PostedMouseEvent] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(),
        inject: { postedMouse.append($0); return true }, injectKey: { postedKeys.append($0); return true },
        clipboard: hostClipboard, fileTransfers: files,
        transferSleep: hostClock.sleep, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    fixture.peer.forwardInput = { [weak hostPeer] in hostPeer?.onInput?(.message($0)) }

    let hostChannel = hostPeer.clipboardChannel
    let controllerChannel = fixture.peer.clipboardChannel
    fixture.peer.isPointerChannelOpen = hostPeer.channelLabels.contains(SessionDataChannelLabel.pointer.rawValue)
    let receiveHover = try #require(hostPeer.onPointer)
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    try #require(controller.clipboardSyncStatus == .enabled)

    let sender = fromHost ? hostChannel : controllerChannel
    let receiver = fromHost ? controllerChannel : hostChannel
    let source = fromHost ? hostClipboard : controllerClipboard
    let target = fromHost ? controllerClipboard : hostClipboard
    let senderClock = fromHost ? hostClock : controllerClock
    source.copy([.fileURL: Data(sample.absoluteString.utf8)])
    try #require(await waitFor(loopbackHangLimit) {
        senderClock.tick()
        return sender.sent.contains { $0.isBinary }
    })
    sender.bufferedAmount = 512 * 1024
    sender.deliver(to: receiver)
    #expect(host.transferPresentation.activeFiles.first?.receiving == !fromHost)
    #expect(controller.transferPresentation.activeFiles.first?.receiving == fromHost)

    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let hover = CGPoint(x: 50, y: 50)
    controller.mouse(.move, at: hover, in: picture)
    controller.displayFrame()
    #expect(fixture.peer.pointerSent == [InputMessage(1, hoverAt: CGPoint(x: 0.5, y: 0.5), modifierFlags: [])])
    receiveHover(.message(try #require(fixture.peer.pointerSent.last)))
    #expect(postedMouse == [PostedMouseEvent(kind: .move, point: CGPoint(x: 400, y: 225))])

    let key: PhysicalKey = "KeyA"
    _ = keyboard.key(key)
    controller.mouse(.down(.left, 1), at: .zero, in: picture)
    #expect(fixture.peer.inputSent.contains { $0.action == .keyDown(key) })
    #expect(fixture.peer.inputSent.contains { $0.action == .down(.left, 1, .zero) })
    try #require(await waitFor(loopbackHangLimit) {
        postedKeys.contains { $0.code == "KeyA" && $0.isDown } &&
            postedMouse.contains { $0.kind == .down(.left) }
    })
    #expect(target.items.isEmpty)

    let invalid = TransferControl(.start, id: UUID(), contentType: "text/plain", byteCount: -1, revision: 2)
    receiver.onTransfer?(.message(try JSONEncoder().encode(invalid), isBinary: false))
    receiver.deliver(to: sender)
    #expect(controller.clipboardNotice == "剪贴板内容无效，未同步")
    #expect(host.transferPresentation.notice == "剪贴板内容无效，未同步")

    let reason: DisconnectReason = networkInterrupted ? .networkInterrupted : .peerEnded
    let ended = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason))
    try await host.receive(ended)
    try await fixture.connection.deliver(ended)
    #expect(controller.state == (networkInterrupted ? .reconnecting : .disconnected(.peerEnded)))
    #expect(host.transferPresentation.activeFiles.isEmpty)
    #expect(controller.transferPresentation.activeFiles.isEmpty)
    #expect(host.transferPresentation.notice == nil)
    #expect(controller.clipboardNotice == nil)
    #expect(postedKeys.contains { $0.code == "KeyA" && !$0.isDown })
    #expect(postedMouse.contains { $0.kind == .up(.left) })
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller])
@MainActor func finderCopyPreservesOnlyOwnerExecution(from role: Device.Role) async throws {
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let script = directory.appending(path: "run.sh")
    let note = directory.appending(path: "note.txt")
    let scriptBytes = Data("#!/bin/sh\nexit 0\n".utf8)
    let noteBytes = Data("hello".utf8)
    try scriptBytes.write(to: script)
    try noteBytes.write(to: note)
    let manager = FileManager.default
    let localMode = try #require(manager.attributesOfItem(atPath: note.path)[.posixPermissions] as? Int)
    try manager.setAttributes([.posixPermissions: 0o7755], ofItemAtPath: script.path)
    try manager.setAttributes([.posixPermissions: 0o655], ofItemAtPath: note.path)

    let hostFolder = directory.appending(path: "host", directoryHint: .isDirectory)
    let controllerFolder = directory.appending(path: "controller", directoryHint: .isDirectory)
    let hostClipboard = SessionTestClipboard()
    let controllerClipboard = SessionTestClipboard()
    let hostClock = SessionTransferClock()
    let controllerClock = SessionTransferClock()
    let fixture = try await ControllerFixture(
        clipboard: controllerClipboard,
        fileTransfers: FileTransferConfiguration(
            receivingFolder: LocalReceivingFolder(directory: controllerFolder, owner: .controller)
        ),
        transferSleep: controllerClock.sleep
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let hostPeer = BufferedHostPeer { _ in }
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: { _ in true },
        clipboard: hostClipboard,
        fileTransfers: FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: hostFolder, owner: .host)),
        transferSleep: hostClock.sleep, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let hostChannel = hostPeer.clipboardChannel
    let controllerChannel = fixture.peer.clipboardChannel
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    try #require(fixture.controller.clipboardSyncStatus == .enabled)

    let (source, target, destination) = role == .host
        ? (hostClipboard, controllerClipboard, controllerFolder)
        : (controllerClipboard, hostClipboard, hostFolder)
    source.copy([script, note].map { [.init(.fileURL, Data($0.absoluteString.utf8))] })
    let received = [script, note].map { destination.appending(path: $0.lastPathComponent) }
    let expectedClipboard = received.map { [ClipboardRepresentation(.fileURL, Data($0.absoluteString.utf8))] }
    try #require(await waitFor(loopbackHangLimit) {
        hostClock.tick()
        controllerClock.tick()
        hostChannel.deliver(to: controllerChannel)
        controllerChannel.deliver(to: hostChannel)
        return target.items == expectedClipboard
    })

    let scriptMode = try #require(manager.attributesOfItem(atPath: received[0].path)[.posixPermissions] as? Int)
    let noteMode = try #require(manager.attributesOfItem(atPath: received[1].path)[.posixPermissions] as? Int)
    #expect(noteMode == (localMode & 0o644))
    #expect(scriptMode == (noteMode | 0o100))
    #expect(try Data(contentsOf: received[0]) == scriptBytes)
    #expect(try Data(contentsOf: received[1]) == noteBytes)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller])
@MainActor func appAndSessionStartupDiscardOnlyTheirStaleTransfers(role: Device.Role) async throws {
    let directory = URL(fileURLWithPath: #filePath)
        .appending(path: "../../../../../.cache/file-transfer-tests/\(UUID())")
        .standardizedFileURL
    defer { try? FileManager.default.removeItem(at: directory) }
    func makeStaleDirectory(for role: Device.Role) throws -> URL {
        let previousApp = LocalReceivingFolder(directory: directory, owner: role)
        let url = try previousApp.makeStagingDirectory()
        try Data([1]).write(to: url.appendingPathComponent("partial.bin"))
        return url
    }
    let startupStale = try makeStaleDirectory(for: role)
    let otherAppStale = try makeStaleDirectory(for: role == .host ? .controller : .host)
    let prefix = ".远程桌面-传输中-\(role.rawValue)-"
    let interrupted = directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: false)
    let userFolder = directory.appendingPathComponent(prefix + "个人资料", isDirectory: true)
    try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: false)
    let finished = directory.appendingPathComponent(prefix + UUID().uuidString)
    try Data([2]).write(to: finished)
    let finishedFolder = directory.appendingPathComponent(".transfer-\(role.rawValue)-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: finishedFolder, withIntermediateDirectories: false)
    let finishedChild = finishedFolder.appendingPathComponent("complete.bin")
    try Data([3]).write(to: finishedChild)
    let link = directory.appendingPathComponent(prefix + UUID().uuidString)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: otherAppStale)
    let folder = LocalReceivingFolder(directory: directory, owner: role)
    let files = FileTransferConfiguration(receivingFolder: folder)
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: role == .controller ? files : nil)
    defer { fixture.connection.finish() }
    let peer = BufferedHostPeer { _ in }
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: { _ in true },
        clipboard: SessionTestClipboard(), fileTransfers: role == .host ? files : nil,
        makePeer: { _, _ in peer }, send: { _ in }
    )
    #expect(try await waitFor(loopbackHangLimit) { !FileManager.default.fileExists(atPath: startupStale.path) })
    #expect(try await waitFor(loopbackHangLimit) { !FileManager.default.fileExists(atPath: interrupted.path) })

    let sessionStale = try makeStaleDirectory(for: role)
    let sessionInterrupted = directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: sessionInterrupted, withIntermediateDirectories: false)
    let otherInstance = LocalReceivingFolder(directory: directory, owner: role)
    let active = try otherInstance.makeStagingDirectory()
    defer { otherInstance.discard(active) }
    let activeChild = active.appendingPathComponent("in-flight.bin")
    try Data([4]).write(to: activeChild)
    if role == .controller {
        try await fixture.startSession()
    } else {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    }
    #expect(try await waitFor(loopbackHangLimit) { !FileManager.default.fileExists(atPath: sessionStale.path) })
    #expect(try await waitFor(loopbackHangLimit) { !FileManager.default.fileExists(atPath: sessionInterrupted.path) })
    #expect(try Data(contentsOf: activeChild) == Data([4]))
    #expect(try Data(contentsOf: finished) == Data([2]))
    #expect(try Data(contentsOf: finishedChild) == Data([3]))
    #expect(try FileManager.default.contentsOfDirectory(atPath: userFolder.path).isEmpty)
    #expect(try Data(contentsOf: otherAppStale.appendingPathComponent("partial.bin")) == Data([1]))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == otherAppStale.path)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false], [true, false])
@MainActor func shutdownDoesNotWaitForAnInterruptedFileWrite(receivingOnHost: Bool, disconnectFirst: Bool) async throws {
    let directory = URL(fileURLWithPath: #filePath)
        .appending(path: "../../../../../.cache/file-transfer-tests/\(UUID())")
        .standardizedFileURL
    let folder = BlockingReceivingFolder(directory: directory, owner: receivingOnHost ? .host : .controller)
    defer { try? FileManager.default.removeItem(at: directory) }
    defer { folder.resumeWrite() }
    let files = FileTransferConfiguration(receivingFolder: folder)
    let fixture = try await ControllerFixture(clipboard: SessionTestClipboard(), fileTransfers: files)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let signaling = HostSignaling()
    let peer = BufferedHostPeer { _ in }
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(), inject: { _ in true },
        clipboard: SessionTestClipboard(), fileTransfers: files, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    let hostChannel = peer.clipboardChannel
    let controllerChannel = fixture.peer.clipboardChannel
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    try #require(fixture.controller.clipboardSyncStatus == .enabled)
    let receiver = receivingOnHost ? hostChannel : controllerChannel

    let id = UUID()
    let manifest = Data(#"[{"root":0,"path":["sample.bin"],"byteCount":1}]"#.utf8)
    let start = TransferControl(.fileStart, id: id, byteCount: 1, manifestByteCount: manifest.count, revision: 1)
    let chunk = TransferChunk(kind: .file, id: id, sequence: 0, payload: manifest + Data([7]))
    receiver.onTransfer?(.message(try JSONEncoder().encode(start), isBinary: false))
    receiver.onTransfer?(.message(chunk.encode(), isBinary: true))
    try #require(await waitFor(loopbackHangLimit) {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) == 1
    })

    if disconnectFirst {
        let ended = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
        if receivingOnHost { try await host.receive(ended) }
        else { try await fixture.connection.deliver(ended) }
        #expect(receiver.onTransfer == nil)
    }

    var didShutDown = false
    let shutdown = Task {
        if receivingOnHost { await signaling.shutdown(engine: host) }
        else { _ = await fixture.controller.shutdown(afterLastWindowClosed: false) }
        didShutDown = true
    }
    try #require(await waitFor(loopbackHangLimit) { receiver.onTransfer == nil })
    // Shutdown returns while the write is still held, even past the host's one-second signaling shutdown budget.
    let returnedWhileWriting = try await waitFor(loopbackHangLimit) { didShutDown } && folder.isHoldingWrite
    #expect(returnedWhileWriting)
    folder.resumeWrite()
    await shutdown.value
    #expect(try await waitFor(loopbackHangLimit) {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
    })
    await host.close()
}

private final class BlockingReceivingFolder: FileReceivingFolder {
    private let folder: LocalReceivingFolder
    private let writeGate = DispatchSemaphore(value: 0)
    private let holding = Mutex(false)

    init(directory: URL, owner: Device.Role) {
        folder = LocalReceivingFolder(directory: directory, owner: owner)
    }

    /// Whether a write is inside `makeStagingDirectory`, held until `resumeWrite()` or the hang limit.
    var isHoldingWrite: Bool { holding.withLock { $0 } }

    func makeStagingDirectory() throws -> URL {
        holding.withLock { $0 = true }
        defer { holding.withLock { $0 = false } }
        let staging = try folder.makeStagingDirectory()
        // A shutdown that waits for the write still ends, after the write is released.
        _ = writeGate.wait(timeout: .now() + .seconds(Int(loopbackHangLimit.components.seconds)))
        return staging
    }

    func resumeWrite() { writeGate.signal() }
    func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL] {
        try folder.publish(roots, from: staging)
    }
    func discard(_ staging: URL) { folder.discard(staging) }
    func discardStaleTransfers() { folder.discardStaleTransfers() }
}

private enum HostClipboardReadInterruption: CaseIterable, Sendable {
    case newCopy, disableSync, endSession
}

@Test(.timeLimit(.minutes(1)), arguments: HostClipboardReadInterruption.allCases)
@MainActor private func sessionKeepsInputIndependentDuringAnInterruptedClipboardRead(
    _ interruption: HostClipboardReadInterruption
) async throws {
    let board = SlowHostPasteboard()
    defer { board.release.signal() }
    let hostClipboard = SystemClipboard(makePasteboard: { board })
    let controllerClipboard = SessionTestClipboard()
    controllerClipboard.copy("原有控制端内容")
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, clipboard: controllerClipboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller

    var receiver = InputChannelReceiver()
    var echoed: [InputMessage] = []
    let hostPeer = BufferedHostPeer { frame in
        guard case let .input(message) = receiver.receive(frame) else { return }
        echoed.append(message)
        fixture.peer.onInput?(.message(message))
    }
    fixture.peer.forwardInput = { [weak hostPeer] message in hostPeer?.onInput?(.message(message)) }
    let hostClock = SessionTransferClock()
    var keys: [PostedKeyEvent] = []
    var buttons: [PostedMouseEvent.Kind] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(),
        inject: { buttons.append($0.kind); return true }, injectKey: { keys.append($0); return true },
        clipboard: hostClipboard, transferSleep: hostClock.sleep, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let hostChannel = hostPeer.clipboardChannel
    let controllerChannel = fixture.peer.clipboardChannel
    func waitForClipboardSync() async throws {
        try #require(await waitFor(loopbackHangLimit) {
            controllerChannel.deliver(to: hostChannel)
            #expect(hostChannel.sent.allSatisfy { !$0.isBinary })
            #expect(hostChannel.controls().allSatisfy { $0.type == .ack })
            hostChannel.deliver(to: controllerChannel)
            return controller.clipboardSyncStatus == .enabled
        })
    }
    hostChannel.open()
    controllerChannel.open()
    try await waitForClipboardSync()

    board.copyNextSample()
    try #require(await waitFor(loopbackHangLimit) {
        hostClock.tick()
        return board.isWaiting
    })
    let key: PhysicalKey = "KeyA"
    _ = keyboard.key(key)
    controller.mouse(.down(.left, 1), at: .zero, in: CGRect(x: 0, y: 0, width: 100, height: 100))
    try #require(await waitFor(loopbackHangLimit) { echoed.count == 2 })
    #expect(echoed == fixture.peer.inputSent.map(echo(for:)))
    #expect(keys.contains { $0.code == "KeyA" && $0.isDown })
    #expect(buttons == [.down(.left)])
    #expect(board.isWaiting)
    #expect(hostChannel.sent.isEmpty)

    switch interruption {
    case .newCopy:
        board.copyNextSample()
    case .disableSync:
        controller.setClipboardSyncEnabled(false)
        controllerChannel.deliver(to: hostChannel)
        hostChannel.deliver(to: controllerChannel)
        #expect(controller.clipboardSyncStatus == .disabled)
    case .endSession:
        let ended = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
        try await host.receive(ended)
        try await fixture.connection.deliver(ended)
        #expect(controller.clipboardSyncStatus == .unavailable)
        await host.close()
        #expect(keys.contains { $0.code == "KeyA" && !$0.isDown })
        #expect(buttons == [.down(.left), .up(.left)])
    }
    #expect(board.isWaiting)
    board.release.signal()
    switch interruption {
    case .newCopy:
        try await hostChannel.waitForTransferEnd(ticking: hostClock)
        hostChannel.deliver(to: controllerChannel)
        #expect(controllerClipboard.items == [
            [.init(.html, Data("<b>后一次复制</b>".utf8)), .init(.plainText, Data("后一次复制".utf8))],
            [.init(.png, Data([0x89, 0x50, 0x4E, 0x47]))],
        ])
        #expect(controllerClipboard.changeCount == 2)
    case .disableSync:
        controller.setClipboardSyncEnabled(true)
        try await waitForClipboardSync()
    case .endSession:
        #expect(hostChannel.sent.isEmpty)
        hostChannel.close()
        controllerChannel.close()
        try #require(await controller.requestSession(with: fixture.host))
        let restarted = SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: []))
        try await fixture.connection.deliver(restarted)
        try await host.receive(restarted)
        hostChannel.open()
        controllerChannel.open()
        try await waitForClipboardSync()
    }
    if interruption != .newCopy {
        #expect(controllerClipboard.text == "原有控制端内容")
        #expect(controllerClipboard.changeCount == 1)
    }
    #expect(board.requestCount == 1)
    await host.close()
    #expect(keys.contains { $0.code == "KeyA" && !$0.isDown })
    #expect(buttons == [.down(.left), .up(.left)])
}

private final class SlowHostPasteboard: NSObject, SystemPasteboardAccess, NSPasteboardItemDataProvider, Sendable {
    private struct State {
        var changeCount = 0
        var isWaiting = false
        var requestCount = 0
    }

    private let state = Mutex(State())
    let release = DispatchSemaphore(value: 0)
    var changeCount: Int { state.withLock { $0.changeCount } }
    var isWaiting: Bool { state.withLock { $0.isWaiting } }
    var requestCount: Int { state.withLock { $0.requestCount } }

    func copyNextSample() { state.withLock { $0.changeCount += 1 } }

    var pasteboardItems: [NSPasteboardItem]? {
        switch changeCount {
        case 0: return []
        case 1:
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [.string, .html])
            return [item]
        default:
            let first = NSPasteboardItem()
            first.setString("<b>后一次复制</b>", forType: .html)
            first.setString("后一次复制", forType: .string)
            let second = NSPasteboardItem()
            second.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
            return [first, second]
        }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        #expect(!Thread.isMainThread)
        let isFirstRequest = state.withLock {
            $0.requestCount += 1
            return $0.requestCount == 1
        }
        if isFirstRequest {
            state.withLock { $0.isWaiting = true }
            let released = release.wait(timeout: .now() + .seconds(5))
            state.withLock { $0.isWaiting = false }
            #expect(released == .success)
        }
        item.setString("尚未读完的旧复制", forType: type)
    }

    func clearContents() -> Int { changeCount }
    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { false }
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func sessionHandlesInputWhileHostClipboardWritesReceivedImage(closeWhileWaiting: Bool) async throws {
    let began = AsyncStream.makeStream(of: Void.self)
    let admitted = AsyncStream.makeStream(of: Bool.self)
    let writeReady = DispatchSemaphore(value: 0)
    defer { writeReady.signal() }
    let hostClipboard = SessionTestClipboard(writer: ClipboardWriter { _, count, operation in
        began.continuation.yield()
        // Longer than the input wait below, so input queued behind this write cannot pass that wait.
        let canWrite = writeReady.wait(timeout: .now() + .seconds(30)) == .success &&
            operation.beginWrite() && operation.claimWriteCommit()
        admitted.continuation.yield(canWrite)
        return canWrite ? .written(changeCount: count + 1) : .changed
    })
    let hostPeer = BufferedHostPeer { _ in }
    var postedKeys: [PostedKeyEvent] = []
    var postedMouse: [PostedMouseEvent] = []
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: GrantedHostPermissionAccess(),
        inject: { postedMouse.append($0); return true }, injectKey: { postedKeys.append($0); return true },
        clipboard: hostClipboard, makePeer: { _, _ in hostPeer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    let controllerClipboard = SessionTestClipboard()
    let controllerClock = SessionTransferClock()
    let controllerChannel = SessionTransferChannel()
    let controller = ClipboardTransfer(clipboard: controllerClipboard, channel: controllerChannel,
                                       role: .controller, sleep: controllerClock.sleep)
    defer { controller.close() }
    let hostChannel = hostPeer.clipboardChannel
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    let image = Data(repeating: 0xA1, count: 2 * 1024 * 1024)
    controllerClipboard.copy([.png: image])
    try await controllerChannel.waitForTransferEnd(ticking: controllerClock)
    controllerChannel.deliver(to: hostChannel)

    var writes = began.stream.makeAsyncIterator()
    try #require(await writes.next() != nil)
    hostPeer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    hostPeer.onInput?(.message(InputMessage(2, .down(.left, 1, .zero))))
    try #require(await waitFor(loopbackHangLimit) {
        postedKeys.contains { $0.code == "KeyA" && $0.isDown } &&
            postedMouse.contains { $0.kind == .down(.left) }
    })
    #expect(hostClipboard.changeCount == 0)
    if closeWhileWaiting { await host.close() }
    writeReady.signal()
    var commits = admitted.stream.makeAsyncIterator()
    #expect(await commits.next() == !closeWhileWaiting)
    if closeWhileWaiting {
        #expect(hostClipboard.changeCount == 0)
    } else {
        try #require(await waitFor(loopbackHangLimit) { hostClipboard.changeCount == 1 })
        #expect(hostClipboard.firstItemContents[.png] == image)
        await host.close()
    }
}

@Test @MainActor func clipboardTransferLeavesDestinationUntouchedWhenADeclaredFormatCannotBeRead() async throws {
    let source = SessionTestClipboard(reader: ClipboardReader {
        .items([[(.plainText, { Data("只读到纯文本".utf8) }), (.html, { nil })]])
    })
    let destination = SessionTestClipboard()
    destination.copy("保留目标剪贴板")

    let hostChannel = SessionTransferChannel()
    let controllerChannel = SessionTransferChannel()
    let sleep: TransferSleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    let host = ClipboardTransfer(clipboard: source, channel: hostChannel, role: .host, sleep: sleep)
    let controller = ClipboardTransfer(clipboard: destination, channel: controllerChannel, role: .controller, sleep: sleep)
    defer { host.close(); controller.close() }

    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)

    source.copy("触发读取")
    host.checkClipboard()
    try #require(await waitFor(loopbackHangLimit) { source.completedReads == 1 })
    host.checkClipboard()
    #expect(hostChannel.sent.count == 1)
    #expect(hostChannel.controls().first?.reason == .invalidContent)
    hostChannel.deliver(to: controllerChannel)
    #expect(destination.text == "保留目标剪贴板")
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func sessionShowsClipboardLimitAndDismissesTheNotice(tooManyItems: Bool) async throws {
    let clipboard = SessionTestClipboard()
    let pollClock = SessionTransferClock()
    let noticeClock = SessionTransferClock()
    let fixture = try await ControllerFixture(clipboard: clipboard, transferSleep: { duration in
        if duration == .seconds(3) {
            try await noticeClock.sleep(duration)
        } else {
            try await pollClock.sleep(duration)
        }
    })
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let controllerChannel = fixture.peer.clipboardChannel
    let hostChannel = SessionTransferChannel()
    let hostClipboard = SessionTestClipboard()
    let hostClock = SessionTransferClock()
    let hostTransfer = ClipboardTransfer(clipboard: hostClipboard, channel: hostChannel, role: .host, sleep: hostClock.sleep)
    defer { hostTransfer.close() }
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    try #require(controller.clipboardSyncStatus == .enabled)

    let oversized: ClipboardContents = tooManyItems
        ? Array(repeating: [.init(.plainText, Data([0x41]))], count: 257)
        : [[.init(.png, Data(repeating: 0xFF, count: 20 * 1024 * 1024 + 1))]]
    let notice = tooManyItems ? "剪贴板项目过多，未同步" : "剪贴板内容超过 20 MB，未同步"
    clipboard.copy(oversized)
    controller.setSessionWindowFocused(true)
    try #require(await waitFor(loopbackHangLimit) { controller.clipboardNotice == notice })
    #expect(controllerChannel.sent.isEmpty)
    noticeClock.tick()
    try #require(await waitFor(loopbackHangLimit) { controller.clipboardNotice == nil })

    hostClipboard.copy(oversized)
    hostTransfer.checkClipboard()
    try #require(await waitFor(loopbackHangLimit) {
        hostChannel.deliver(to: controllerChannel)
        return controller.clipboardNotice == notice
    })
    #expect(clipboard.changeCount == 1)

    controllerChannel.close()
    #expect(controller.clipboardNotice == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionClipboardPreferenceSurvivesControllerRestart() async throws {
    var savedPreference: Bool?
    let first = try await ControllerFixture(saveClipboardSyncPreference: { savedPreference = $0 })
    defer { first.connection.finish() }
    first.controller.setClipboardSyncEnabled(false)

    let next = try await ControllerFixture(
        clipboard: SessionTestClipboard(), clipboardSyncEnabled: try #require(savedPreference as Bool?)
    )
    defer { next.connection.finish() }
    try await next.startSession()
    next.peer.clipboardChannel.open()
    #expect(!next.controller.clipboardSyncEnabled)
    #expect(next.peer.clipboardChannel.controls().first?.enabled == false)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func shutdownStopsClipboardSyncWhileWaitingForInputRelease(afterLastWindowClosed: Bool) async throws {
    let clipboard = SessionTestClipboard()
    let clock = SessionTransferClock()
    // Holds the 300 ms wait for the host to end the session until the test has checked the shutdown.
    let shutdownClock = ReconnectClock()
    let fixture = try await ControllerFixture(
        now: { shutdownClock.now }, sleepUntil: shutdownClock.sleep, clipboard: clipboard, transferSleep: clock.sleep
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    clipboard.copy("关窗前的本机文本")
    let controllerChannel = fixture.peer.clipboardChannel
    let hostChannel = SessionTransferChannel()
    let hostClipboard = SessionTestClipboard()
    let hostClock = SessionTransferClock()
    let hostTransfer = ClipboardTransfer(clipboard: hostClipboard, channel: hostChannel, role: .host, sleep: hostClock.sleep)
    defer { hostTransfer.close() }
    hostChannel.open()
    controllerChannel.open()
    controllerChannel.deliver(to: hostChannel)
    hostChannel.deliver(to: controllerChannel)
    try #require(fixture.controller.clipboardSyncStatus == .enabled)

    hostClipboard.copy("主机在途文本")
    try await hostChannel.waitForTransferEnd(ticking: hostClock)
    let inFlight = hostChannel.takeMessages()
    let beforeEnd = inFlight.dropLast()
    let end = try #require(inFlight.last)
    for frame in beforeEnd { controllerChannel.onTransfer?(frame) }

    var signalingClosed = false
    fixture.connection.onClose = { signalingClosed = true }
    let shutdown = Task { await fixture.controller.shutdown(afterLastWindowClosed: afterLastWindowClosed) }
    let release = try #require(await fixture.peer.waitForInput(.releaseAll))
    #expect(fixture.controller.state == .disconnected(.controllerDisconnected))

    let beforeDelivery = clipboard.changeCount
    controllerChannel.onTransfer?(end)
    #expect(clipboard.text == "关窗前的本机文本")
    #expect(clipboard.changeCount == beforeDelivery)
    #expect(controllerChannel.takeMessages().isEmpty)

    clipboard.copy("关窗期间的本机文本")
    let sentDuringShutdown = try await waitFor(.milliseconds(40), interval: .milliseconds(2)) {
        clock.tick()
        return !controllerChannel.sent.isEmpty
    }
    #expect(!sentDuringShutdown)
    #expect(!fixture.peer.closed)
    #expect(!signalingClosed)
    fixture.peer.onInput?(.message(echo(for: release)))
    try #require(await waitFor(loopbackHangLimit) { !fixture.peer.sessionEndsSent.isEmpty })
    shutdownClock.advance(to: .milliseconds(300))

    let hostID = await shutdown.value
    #expect(hostID == (afterLastWindowClosed ? fixture.host.installationID : nil))
    #expect(fixture.peer.closed)
    #expect(signalingClosed)
}

@MainActor private final class SessionTestClipboard: Clipboard {
    private let reader: ClipboardReader?
    private let writer: ClipboardWriter?
    private(set) var completedReads = 0
    private(set) var changeCount = 0
    private(set) var items: ClipboardContents = []
    var firstItemContents: [ClipboardFormat: Data] {
        Dictionary(uniqueKeysWithValues: items.first?.map { ($0.format, $0.data) } ?? [])
    }
    var text: String? { firstItemContents[.plainText].flatMap { String(data: $0, encoding: .utf8) } }

    init(reader: ClipboardReader? = nil, writer: ClipboardWriter? = nil) {
        self.reader = reader
        self.writer = writer
    }

    func observeChange(operation: ClipboardOperation, completion: @escaping @MainActor (ClipboardChange?) -> Void) {
        completion(ClipboardChange(count: changeCount))
    }

    func readContents(at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
                      completion: @escaping @MainActor (ClipboardSnapshot) -> Void) {
        if let reader {
            reader.readContents(at: changeCount, maximumBytes: maximumBytes, operation: operation) { [weak self] snapshot in
                self?.completedReads += 1
                completion(snapshot)
            }
        } else {
            completion(.contents(items))
        }
    }

    func writeContents(_ contents: ClipboardContents, at expectedCount: Int, operation: ClipboardOperation,
                       completion: @escaping @MainActor (ClipboardWriteResult) -> Void) {
        guard !operation.isCancelled, changeCount == expectedCount else {
            completion(.changed)
            return
        }
        if let writer {
            writer.writeContents(contents, at: expectedCount, operation: operation) { [weak self] result in
                if let self, case let .written(count) = result {
                    items = contents
                    changeCount = count
                }
                completion(result)
            }
        } else {
            guard operation.beginWrite(), operation.claimWriteCommit() else {
                completion(.changed)
                return
            }
            copy(contents)
            completion(.written(changeCount: changeCount))
        }
    }

    func copy(_ text: String) {
        copy([.plainText: Data(text.utf8)])
    }

    func copy(_ contents: [ClipboardFormat: Data]) {
        copy([ClipboardFormat.allCases.compactMap { format in
            contents[format].map { ClipboardRepresentation(format, $0) }
        }])
    }

    func copy(_ items: ClipboardContents) {
        self.items = items
        changeCount += 1
    }
}

@MainActor private final class SessionTransferClock {
    private var waiting: AsyncStream<Void>.Continuation?
    private var tickPending = false

    func sleep(_: Duration) async throws {
        try Task.checkCancellation()
        if tickPending {
            tickPending = false
            return
        }
        // Cancelling one poll must not terminate the clock for a later channel.
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiting = continuation
        var iterator = stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
    }

    func tick() {
        let continuation = waiting
        waiting = nil
        if let continuation, case .enqueued = continuation.yield() { return }
        tickPending = true
    }
}

@MainActor private final class SessionTransferChannel: TransferChannel {
    var onTransfer: ((TransferChannelEvent) -> Void)?
    var bufferedAmount: UInt64?
    var rejectedControl: TransferControl.Kind?
    private(set) var sent: [(Data, isBinary: Bool)] = []
    private var fileTransferClock: SessionTransferClock?

    func open() {
        bufferedAmount = 0
        onTransfer?(.opened)
    }

    func close() {
        bufferedAmount = nil
        onTransfer?(.closed)
    }

    func sendTransfer(_ data: Data, isBinary: Bool) -> Bool {
        guard bufferedAmount != nil else { return false }
        if let rejectedControl, !isBinary,
           (try? JSONDecoder().decode(TransferControl.self, from: data).type) == rejectedControl { return false }
        sent.append((data, isBinary))
        if isBinary { fileTransferClock?.tick() }
        return true
    }

    func controls() -> [TransferControl] {
        sent.compactMap { data, isBinary in
            isBinary ? nil : try? JSONDecoder().decode(TransferControl.self, from: data)
        }
    }

    func receive(_ control: TransferControl) throws {
        onTransfer?(.message(try JSONEncoder().encode(control), isBinary: false))
    }

    func acknowledgeClipboardPolicy() throws {
        let policy = try #require(controls().last { $0.type == .clipboardSync })
        try receive(TransferControl(.ack, id: policy.transferID))
    }

    func takeChunks() -> [TransferChunk] {
        let chunks = sent.compactMap { data, isBinary in isBinary ? TransferChunk(packet: data) : nil }
        sent.removeAll { $0.isBinary }
        return chunks
    }

    func finishFileTransfer(_ start: TransferControl, ticking clock: SessionTransferClock) async throws {
        // Continue sending each window on the fake clock while the receiver drains it.
        fileTransferClock = clock
        defer { fileTransferClock = nil }
        let wireBytes = try #require(start.byteCount) + #require(start.manifestByteCount)
        let chunkSize = TransferChunk.maximumPayloadSize
        let chunkCount = (wireBytes + chunkSize - 1) / chunkSize
        let id = start.transferID
        var nextSequence = 0
        while nextSequence < chunkCount {
            let creditedSequence = min(nextSequence + 32, chunkCount)
            let receivedBatch = try await waitFor(loopbackHangLimit, interval: .milliseconds(1)) {
                clock.tick()
                for chunk in takeChunks() {
                    try #require(chunk.kind == .file && chunk.id == id && chunk.sequence == UInt32(nextSequence))
                    nextSequence += 1
                }
                return nextSequence == creditedSequence
            }
            try #require(receivedBatch)
            try receive(TransferControl(.fileProgress, id: id, nextSequence: creditedSequence))
        }
        try #require(await waitFor(loopbackHangLimit) {
            clock.tick()
            return controls().contains { $0.type == .fileEnd && $0.transferID == id }
        })
        #expect(controls().last?.transferID == id)
        try receive(TransferControl(.fileAck, id: id))
    }

    func waitForTransferEnd(ticking clock: SessionTransferClock) async throws {
        try #require(await waitFor(loopbackHangLimit) {
            if controls().contains(where: { $0.type == .end }) { return true }
            clock.tick()
            return false
        })
    }

    func takeMessages() -> [TransferChannelEvent] {
        let messages = sent.map { TransferChannelEvent.message($0.0, isBinary: $0.isBinary) }
        sent.removeAll()
        return messages
    }

    func deliver(to other: SessionTransferChannel) {
        for message in takeMessages() {
            other.onTransfer?(message)
        }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func networkFailureEndsCursorSyncAndNextSessionSendsImageAgain() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    fixture.controller.setPointerOverVideo(true)
    let capture = InputTestCapture()
    var received: [CursorShape] = []
    func makeHostPeer() -> BufferedHostPeer {
        var receiver = InputChannelReceiver()
        let peer = BufferedHostPeer { frame in
            guard case let .cursor(shape) = receiver.receive(frame) else { return }
            received.append(shape)
            fixture.peer.onCursor?(shape)
        }
        peer.drain()
        return peer
    }
    let first = makeHostPeer()
    let second = makeHostPeer()
    var peers = [first, second]
    let host = HostSessionEngine(capture: capture, access: GrantedHostPermissionAccess(), cursorSource: capture, makePeer: { _, _ in peers.removeFirst() }) {
        if $0.kind == .sessionEnded { try await fixture.connection.deliver($0) }
    }
    let image = try #require(smallCursorPNG)
    let arrow = CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: image)

    try await fixture.startSession()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let reportPath = try #require(first.onPathChange)
    let reportInput = try #require(first.onInput)
    await reportPath(.direct)
    reportInput(.opened)
    await fixture.peer.onPathChange?(.direct)
    let sample = try #require(capture.sample)
    await sample(arrow)
    #expect(host.state == .direct)
    #expect(fixture.controller.state == .direct)
    #expect(fixture.controller.videoCursor?.hotSpot == NSPoint(x: 0, y: 1))

    await reportPath(.failed)
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.controller.videoCursor == nil)
    #expect(capture.sample == nil)

    try #require(await fixture.controller.requestSession(with: fixture.host))
    let next = SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: []))
    try await fixture.connection.deliver(next)
    try await host.receive(next)
    await sample(CursorShape(hash: "arrow", hotSpotX: 1, hotSpotY: 0, image: image))
    #expect(fixture.controller.videoCursor == nil)

    let newSample = try #require(capture.sample)
    await newSample(arrow)
    #expect(received == [arrow, arrow])
    #expect(fixture.controller.videoCursor?.hotSpot == NSPoint(x: 0, y: 1))
    await host.close()
}

@MainActor private final class BufferedHostPeer: HostSessionPeer {
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    let clipboardChannel = SessionTransferChannel()
    var transferChannel: (any TransferChannel)? { clipboardChannel }
    func readStatistics() async -> PeerStatistics { PeerStatistics() }
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool { true }
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool { false }
    var beforeFinalStatistics: (() -> Void)?
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> {
        Task {
            beforeFinalStatistics?()
            close()
            return nil
        }
    }
    var onPathChange: PeerPathHandler?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    let hasInputBufferCapacity = true
    var rejectPointerCreation = false
    private(set) var channelLabels: [String] = []
    var acceptsInput: () -> Bool = { true }
    let backpressure = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private let receive: (Data) -> Void
    private let limit: UInt64 = 256 * 1024
    private var buffered: UInt64 = 192 * 1024
    private var holdsWrites = true

    init(receive: @escaping (Data) -> Void) { self.receive = receive }

    func sendInput(_ message: InputMessage) -> Bool {
        guard acceptsInput(), let frame = try? JSONEncoder().encode(message) else { return false }
        return write(frame)
    }

    func sendCursor(_ shape: CursorShape) async -> Bool {
        await shape.send(bufferedAmount: {
            if buffered > 1_024 { backpressure.continuation.yield() }
            return buffered
        }, write: write)
    }

    private func write(_ frame: Data) -> Bool {
        let size = UInt64(frame.count)
        guard buffered + size <= limit else { return false }
        if holdsWrites { buffered += size }
        receive(frame)
        return true
    }

    func drain() {
        holdsWrites = false
        buffered = 0
    }

    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        InputTestVideoSink()
    }
    func createDataChannel(label: String) throws {
        if rejectPointerCreation, label == SessionDataChannelLabel.pointer.rawValue {
            throw CocoaError(.featureUnsupported)
        }
        channelLabels.append(label)
    }
    func makeOffer() async throws -> String { "local-offer" }
    func makeAnswer() async throws -> String { "local-answer" }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {}
}

@MainActor private final class InputTestCapture: DisplayCapture, CursorSource {
    let frameCounts = CaptureFrameCounts()
    var mainDisplay: SharedDisplayConfiguration?
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    func checkScreenRecording() async throws {}
    private(set) var displayBounds: CGRect?
    private(set) var sample: ((CursorShape) async -> Void)?
    private var videoSink: (any SharedDisplayVideoSink)?
    var isCapturing: Bool { videoSink != nil }

    init(size: CGSize = CGSize(width: 800, height: 450)) {
        mainDisplay = SharedDisplayConfiguration(id: 1, logicalSize: size, pixelSize: size)
        displayBounds = CGRect(origin: .zero, size: size)
    }

    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        // Like ScreenCaptureKit, a start captures the display as it is now.
        if let mainDisplay { displayBounds = CGRect(origin: .zero, size: mainDisplay.logicalSize) }
        videoSink = sink
    }

    /// Changes the display the way someone at the Mac mini would, then lets AppKit report it.
    func changeDisplay(to size: CGSize) {
        mainDisplay = SharedDisplayConfiguration(id: 1, logicalSize: size, pixelSize: size)
        onDisplayConfigurationChange?()
    }
    func refreshStaticFrame() {}
    func stop() async { videoSink = nil }
    func deliverFrame(_ buffer: CVPixelBuffer) throws {
        let sink = try #require(videoSink)
        sink.capture(buffer, timestampNanoseconds: Int64(DispatchTime.now().uptimeNanoseconds))
    }
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

private final class InputTestVideoSink: SharedDisplayVideoSink {
    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool { true }
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedControllerAnswerNotifiesHost() async throws {
    struct BadAnswer: Error {}
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    fixture.peer.beforeAnswer = { throw BadAnswer() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.offer(sessionID: "session-1", sdp: "invalid")))
    var closure = fixture.peer.closure.stream.makeAsyncIterator()
    _ = await closure.next()
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .networkInterrupted)))
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteEndClosesControllerWhileAnswerIsPending() async throws {
    let fixture = try await ControllerFixture()
    let answering = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    defer {
        release.continuation.finish()
        fixture.connection.finish()
    }
    fixture.peer.beforeAnswer = {
        answering.continuation.yield()
        for await _ in release.stream { break }
    }
    try await fixture.startSession()
    let offer = Task {
        try await fixture.connection.deliver(SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer")))
    }
    var pending = answering.stream.makeAsyncIterator()
    _ = await pending.next()
    // Release the fake eventually so a blocked signaling reader fails the test without hanging it.
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    #expect(fixture.controller.state == .disconnected(.hostDisconnected))
    #expect(fixture.peer.closed)
    #expect(!fixture.connection.sent.contains { $0.kind == .answer })
    release.continuation.finish()
    try await offer.value
    try #require(await fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerReportsPathsAndDisconnectReasons() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    for reason in [DisconnectReason.networkInterrupted, .peerEnded, .hostDisconnected] {
        try await fixture.startSession()
        #expect(fixture.controller.state == .connecting)
        await fixture.peer.onPathChange?(.direct)
        #expect(fixture.controller.state == .direct)
        switch reason {
        case .networkInterrupted: await fixture.peer.onPathChange?(.failed)
        case .peerEnded: await fixture.controller.disconnect()
        default:
            try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason)))
        }
        #expect(fixture.controller.state == .disconnected(reason))
        // The user's own「断开」says so; the Go service still hears `peerEnded` (DKS-541).
        #expect(fixture.controller.stateLabel
                == (reason == .peerEnded ? "你断开了会话" : SessionState.disconnected(reason).label))
        if reason != .hostDisconnected {
            #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason)))
        }
    }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostBusy)))
    #expect(fixture.controller.state == .disconnected(.hostBusy))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerDisplaysSharedDisplayChangeAndCanRequestAnotherSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    await fixture.peer.onPathChange?(.direct)
    let sent = fixture.connection.sent

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .sharedDisplayChanged)))

    #expect(fixture.controller.state.label == "已断开（共享显示器已变化）")
    #expect(fixture.peer.closed)
    #expect(fixture.connection.sent == sent)
    try #require(await fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerReportsTheSelectedICEPathAndCanDisconnectFromRelay() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let reportPath = try #require(fixture.peer.onPathChange)

    func selectPair(_ local: ICECandidateType, _ remote: ICECandidateType) async {
        fixture.peer.report = PeerStatistics(selectedCandidatePair: .init(
            localType: local, remoteType: remote, roundTripTimeSeconds: nil
        ))
        await reportPath(PeerPath(localCandidateType: local, remoteCandidateType: remote))
    }

    #expect(fixture.controller.state.label == "连接中")
    await selectPair(.host, .host)
    #expect(fixture.controller.state.label == "直连")
    #expect(await fixture.controller.sampleStatistics()?.path == .direct)
    await selectPair(.host, .relay)
    #expect(fixture.controller.state.label == "中继")
    #expect(await fixture.controller.sampleStatistics()?.path == .relay)
    await selectPair(.serverReflexive, .host)
    #expect(fixture.controller.state.label == "直连")
    await selectPair(.relay, .host)
    #expect(fixture.controller.state.label == "中继")
    #expect(fixture.controller.state.active)

    await fixture.controller.disconnect()
    await reportPath(.failed)
    #expect(fixture.controller.stateLabel == "你断开了会话")
    #expect(fixture.peer.closed)
    #expect(fixture.connection.sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func controllerShowsTheCurrentPathAsICERecovers(directSelectedDuringRead: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let peer = fixture.peer
    let reportPath = try #require(peer.onPathChange)

    await peer.selectICEPair(.host, .relay)
    #expect(fixture.controller.state.label == "中继")
    #expect(await fixture.controller.sampleStatistics()?.path == .relay)

    peer.report = PeerStatistics()
    if directSelectedDuringRead {
        peer.onReadStatistics = { [weak peer] in
            guard let peer else { return PeerStatistics() }
            let oldReport = peer.report
            peer.onReadStatistics = nil
            await peer.selectICEPair(.host, .host)
            return oldReport
        }
    }
    await peer.simulateICEInterruption()
    if !directSelectedDuringRead {
        #expect(fixture.controller.state.label == "连接中")
        let statistics = try #require(await fixture.controller.sampleStatistics())
        #expect(statistics.path == nil)
        await peer.selectICEPair(.host, .host)
    }
    #expect(fixture.controller.state.label == "直连")
    #expect(await fixture.controller.sampleStatistics()?.path == .direct)

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(
        sessionID: "session-1", reason: .sharedDisplayChanged
    )))
    await reportPath(.connecting)
    #expect(fixture.controller.state.label == "已断开（共享显示器已变化）")
    #expect(fixture.peer.closed)
}

@Test(.timeLimit(.minutes(1))) @MainActor func establishedSessionStaysOpenWhenWebRTCFails() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.direct)
    await fixture.peer.onPathChange?(.failed)

    #expect(fixture.controller.state.active)
    #expect(fixture.controller.state.label == "正在重新连接…")
    #expect(fixture.controller.sessionHostID == fixture.host.installationID)
    #expect(fixture.peer.closed)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func visibleSessionRetriesBeforeInputOpens(signalingInterrupted: Bool) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.controller.setSessionPictureReady(true)
    if signalingInterrupted {
        fixture.connection.finish()
    } else {
        await fixture.peer.onPathChange?(.failed)
    }
    try #require(await waitFor(loopbackHangLimit) { fixture.controller.state == .reconnecting })
    #expect(fixture.controller.sessionHostID == fixture.host.installationID)
    #expect(fixture.peer.closed)
    #expect(fixture.peer.inputSent.isEmpty)
}

@MainActor final class ReconnectClock {
    private let origin = ContinuousClock.now
    private var elapsed = Duration.zero
    private var waiting: [(ContinuousClock.Instant, AsyncStream<Void>.Continuation)] = []
    var now: ContinuousClock.Instant { origin + elapsed }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        if now >= deadline { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiting.append((deadline, continuation))
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func advance(to seconds: Int, wakeWaiters: Bool = true) {
        advance(to: .seconds(seconds), wakeWaiters: wakeWaiters)
    }

    func advance(to time: Duration, wakeWaiters: Bool = true) {
        elapsed = time
        guard wakeWaiters else { return }
        let ready = waiting.filter { $0.0 <= now }
        waiting.removeAll { $0.0 <= now }
        for (_, continuation) in ready { continuation.finish() }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func reconnectUsesCappedBackoffAndStopsAtSixtySeconds() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    #expect(fixture.controller.state == .reconnecting)

    let request = SignalingMessage(.sessionRequest(hostInstallationID: fixture.host.installationID, reconnecting: true))
    var count = 1
    for time in [1, 3, 7, 15, 23, 31, 39, 47, 55] {
        clock.advance(to: time - 1)
        await Task.yield()
        #expect(fixture.connection.requestedHosts.count == count)
        clock.advance(to: time)
        count += 1
        try #require(await waitFor(loopbackHangLimit) {
            fixture.connection.requestedHosts.count == count
        })
        #expect(fixture.connection.sent.last == request)
        try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostDisconnected)))
    }

    clock.advance(to: 59)
    await Task.yield()
    #expect(fixture.controller.state == .reconnecting)
    clock.advance(to: 60)
    try #require(await waitFor(loopbackHangLimit) { !fixture.controller.state.active })
    #expect(fixture.controller.state == .disconnected(.hostOffline))
    #expect(fixture.controller.sessionHostID == nil)
    #expect(fixture.connection.requestedHosts.count == 10)
}

@Test(.timeLimit(.minutes(1))) @MainActor func stalledMediaNegotiationUsesTheSameBackoffAndDeadline() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)

    let request = SignalingMessage(.sessionRequest(hostInstallationID: fixture.host.installationID, reconnecting: true))
    var stalledID = "session-1"
    for (attempt, time) in [1, 3, 7, 15, 23, 31, 39, 47, 55].enumerated() {
        clock.advance(to: time - 1)
        await Task.yield()
        #expect(fixture.connection.requestedHosts.count == attempt + 1)
        clock.advance(to: time)
        let end = SignalingMessage(.sessionEnded(sessionID: stalledID, reason: .networkInterrupted))
        try #require(await waitFor(loopbackHangLimit) {
            Array(fixture.connection.sent.suffix(2)) == [end, request] &&
                fixture.connection.requestedHosts.count == attempt + 2
        })
        stalledID = "attempt-\(attempt)"
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: stalledID, iceServers: [])))
        #expect(fixture.controller.state == .reconnecting)
    }

    clock.advance(to: 60)
    let lastEnd = SignalingMessage(.sessionEnded(sessionID: stalledID, reason: .networkInterrupted))
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.sent.last == lastEnd })
    #expect(fixture.controller.state == .disconnected(.reconnectTimedOut))
    #expect(fixture.controller.sessionHostID == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func mediaArrivingAtAnAttemptDeadlineCannotRestoreInput() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.requestedHosts.count == 2 })
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "late-frame", iceServers: [])))
    fixture.peer.onInput?(.opened)
    await fixture.peer.onPathChange?(.direct)

    clock.advance(to: 3, wakeWaiters: false)
    fixture.controller.setSessionPictureReady(true)
    #expect(fixture.controller.state == .reconnecting)
    #expect(fixture.peer.inputSent.isEmpty)

    clock.advance(to: 3)
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.requestedHosts.count == 3 })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func firstFrameRestoresTheSessionBeforeInputOpens(lateDisplayChange: Bool) async throws {
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let keyboard = FakeKeyboardTap()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: keyboard,
        now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionWindowFocused(true)
    controller.setSessionPictureReady(true)
    original.onInput?(.opened)
    await original.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })

    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    await replacement.onPathChange?(.direct)
    replacement.isPointerChannelOpen = true
    clock.advance(to: .milliseconds(2_900))
    controller.setSessionPictureReady(true)
    #expect(controller.state == .direct)
    #expect(controller.reconnectStartedAt == nil)

    if lateDisplayChange {
        try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "original", reason: .sharedDisplayChanged)))
        #expect(controller.state == .disconnected(.sharedDisplayChanged))
        #expect(replacement.closed)
        let end = SignalingMessage(.sessionEnded(sessionID: "replacement", reason: .peerEnded))
        try #require(await waitFor(loopbackHangLimit) { connection.sent.last == end })
        #expect(connection.requestedHosts.count == 2)
        return
    }

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.5, y: 0.5)
    clock.advance(to: .milliseconds(3_100))
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    controller.mouse(.move, at: point, in: picture)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    controller.displayFrame()
    #expect(!keyboard.key("KeyA"))
    #expect(replacement.inputSent.isEmpty)
    #expect(replacement.pointerSent.isEmpty)

    replacement.onInput?(.opened)
    try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "original", reason: .sharedDisplayChanged)))
    #expect(keyboard.key("KeyB"))
    #expect(replacement.inputSent.map(\.action) == [.releaseAll, .keyDown("KeyB")])
    #expect(!replacement.closed)
    #expect(controller.sessionHostID == host.installationID)
    #expect(connection.requestedHosts.count == 2)
}

@Test(.timeLimit(.minutes(1)))
@MainActor func lateEndOfTheOriginalSessionKeepsAReplacementWhoseInputOpenedBeforeItsFirstFrame() async throws {
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap(),
        now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    original.onInput?(.opened)
    await original.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    await replacement.onPathChange?(.direct)

    // The replacement's input opens before its first frame, then the original session's end arrives late.
    replacement.onInput?(.opened)
    try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "original", reason: .sharedDisplayChanged)))
    #expect(!replacement.closed)
    #expect(controller.state == .reconnecting)

    controller.setSessionPictureReady(true)
    #expect(controller.state == .direct)
    #expect(controller.reconnectStartedAt == nil)
    #expect(!replacement.closed)
    #expect(!connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "replacement", reason: .peerEnded))))
    #expect(connection.requestedHosts.count == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func reconnectWaitsForTheGoServiceCloseReplyOrAbortsAfterOneSecond(closesEarly: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let stalled = FakeSignalingConnection()
    let closeReply = AsyncStream<Void>.makeStream()
    stalled.waitForCloseReply = {
        var replies = closeReply.stream.makeAsyncIterator()
        _ = await replies.next()
    }
    var stalledClosing = false
    stalled.onClose = { stalledClosing = true }
    let replacement = FakeSignalingConnection {
        #expect(closesEarly ? stalled.ended : stalled.aborted)
    }
    var registration: CheckedContinuation<Void, Never>?
    stalled.forward = { message in
        if message.kind == .registerController {
            await withCheckedContinuation { registration = $0 }
        }
    }
    var connections = [original, stalled, replacement]
    let oldPeer = AnswerPeer()
    let newPeer = AnswerPeer()
    var peers = [oldPeer, newPeer]
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { _ in connections.isEmpty ? nil : connections.removeFirst() },
        now: { clock.now }, sleepUntil: clock.sleep
    )
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    defer {
        original.finish()
        stalled.finish()
        replacement.finish()
        registration?.resume()
        closeReply.continuation.finish()
    }
    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.state == .reconnecting })
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { registration != nil })

    #expect(!stalledClosing)
    clock.advance(to: 3)
    // The registration answers only after the next attempt has started closing the stalled connection.
    try #require(await waitFor(loopbackHangLimit) { stalledClosing })
    registration?.resume()
    registration = nil
    try #require(await waitFor(loopbackHangLimit) { stalled.ended })

    clock.advance(to: .milliseconds(3_999))
    try await Task.sleep(for: .milliseconds(50))
    #expect(replacement.sent.isEmpty)
    #expect(!stalled.aborted)
    if closesEarly {
        closeReply.continuation.finish()
    } else {
        clock.advance(to: 4)
    }
    try await replacement.waitForRegistration()
    #expect(stalled.aborted == !closesEarly)
    #expect(controller.state == .reconnecting)
    try await replacement.deliver(SignalingMessage(.deviceList([host])))
    try #require(await waitFor(loopbackHangLimit) { replacement.requestedHosts == [host.installationID] })
    try await replacement.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    await newPeer.onPathChange?(.direct)
    controller.setSessionPictureReady(true)
    #expect(controller.state == .direct)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func lateRegistrationReplacingAnAttemptKeepsTheOriginalReconnectBudget(recovers: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let stalled = FakeSignalingConnection()
    let closeReply = AsyncStream<Void>.makeStream()
    var waitingForClose = false
    stalled.waitForCloseReply = {
        waitingForClose = true
        var replies = closeReply.stream.makeAsyncIterator()
        _ = await replies.next()
    }
    let replaced = FakeSignalingConnection()
    let retryTimes = recovers ? [7] : [7, 15, 23, 31, 39, 47, 55]
    let retries = retryTimes.map { _ in FakeSignalingConnection() }
    let listConnection = FakeSignalingConnection()
    let sockets = [original, stalled, replaced] + retries + [listConnection]
    var connections = sockets.makeIterator()
    let oldPeer = AnswerPeer()
    let newPeer = AnswerPeer()
    var peers = [oldPeer, newPeer].makeIterator()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1",
        makePeer: { _, _ in
            let peer = peers.next()
            return try #require(peer)
        },
        makeConnection: { _ in connections.next() },
        now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        for socket in sockets { socket.finish() }
        closeReply.continuation.finish()
    }
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let request = SignalingMessage(.sessionRequest(hostInstallationID: host.installationID, reconnecting: true))
    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(list)
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.state == .reconnecting })
    let startedAt = try #require(controller.reconnectStartedAt)

    clock.advance(to: 1)
    try await stalled.waitForRegistration()
    clock.advance(to: 3)
    try #require(await waitFor(loopbackHangLimit) { waitingForClose })
    clock.advance(to: 4)
    try #require(await waitFor(loopbackHangLimit) { !replaced.sent.isEmpty })
    #expect(stalled.aborted)
    try await replaced.deliver(list)
    try #require(await waitFor(loopbackHangLimit) { replaced.sent.last == request })
    // A's registration reaches the Go service after B's, so B receives 4001.
    replaced.finish(throwing: .replaced)
    try #require(await waitFor(loopbackHangLimit) { replaced.ended })

    for (time, connection) in zip(retryTimes, retries) {
        clock.advance(to: time - 1)
        await Task.yield()
        #expect(connection.sent.isEmpty)
        #expect(controller.state == .reconnecting)
        #expect(controller.reconnectStartedAt == startedAt)
        #expect(controller.sessionHostID == host.installationID)
        #expect(controller.hosts == [host])

        clock.advance(to: time)
        try #require(await waitFor(loopbackHangLimit) { !connection.sent.isEmpty })
        try await connection.deliver(list)
        try #require(await waitFor(loopbackHangLimit) { connection.sent.last == request })
        if recovers {
            try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "recovered", iceServers: [])))
            await newPeer.onPathChange?(.direct)
            controller.setSessionPictureReady(true)
            #expect(controller.state == .direct)
            #expect(controller.sessionHostID == host.installationID)
            #expect(controller.reconnectStartedAt == nil)
        } else {
            connection.finish(throwing: .replaced)
            try #require(await waitFor(loopbackHangLimit) { connection.ended })
        }
    }

    clock.advance(to: 59)
    await Task.yield()
    #expect(controller.state == (recovers ? .direct : .reconnecting))
    clock.advance(to: 60)
    if !recovers {
        try #require(await waitFor(loopbackHangLimit) { controller.state == .disconnected(.serverUnreachable) })
        #expect(controller.sessionHostID == nil)
        try #require(await waitFor(loopbackHangLimit) { !listConnection.sent.isEmpty })
        try await listConnection.deliver(list)
        #expect(listConnection.requestedHosts.isEmpty)
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false], [9, 10])
@MainActor func signalingReplacementStopsOnlyIfItRepeatsWithinTenSeconds(
    hasSession: Bool, repeatedAt: Int
) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let retry = FakeSignalingConnection()
    let laterRetry = FakeSignalingConnection()
    let connections = [original, retry, laterRetry]
    var upcoming = connections.makeIterator()
    let peer = AnswerPeer()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in upcoming.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { for connection in connections { connection.finish() } }

    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(list)
    if hasSession {
        try #require(await controller.requestSession(with: host))
        try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
        peer.onInput?(.opened)
    }

    original.finish(throwing: .replaced)
    try #require(await waitFor(loopbackHangLimit) { !retry.sent.isEmpty })
    #expect(controller.serverStatus == .reconnecting)
    #expect(controller.hosts == [host])
    #expect(controller.state == (hasSession ? .disconnected(.networkInterrupted) : .idle))
    #expect(controller.sessionHostID == nil)
    #expect(controller.reconnectStartedAt == nil)
    #expect(peer.closed == hasSession)
    try await retry.deliver(list)
    #expect(controller.serverStatus == .connected("server"))
    #expect(retry.requestedHosts.isEmpty)

    clock.advance(to: repeatedAt)
    retry.finish(throwing: .replaced)
    if repeatedAt == 10 {
        try #require(await waitFor(loopbackHangLimit) { !laterRetry.sent.isEmpty })
        try await laterRetry.deliver(list)
        #expect(controller.serverStatus == .connected("server"))
        #expect(laterRetry.requestedHosts.isEmpty)
        laterRetry.finish(throwing: .replaced)
    }
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.replaced) })
    #expect(ServerConnectionFailure.replaced.localizedDescription == "控制端已在另一处连接")
    clock.advance(to: 60)
    await Task.yield()
    #expect(controller.serverStatus == .failed(.replaced))
    if repeatedAt == 9 { #expect(laterRetry.sent.isEmpty) }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func signalingLossPreservesTheOpenPeerAndItsSessionID(endsWhileOffline: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    let peer = AnswerPeer()
    var connections = [original, restored].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        original.finish()
        restored.finish()
    }

    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(list)
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], confirmInputChannel: true
    )))
    let inputReady = SignalingMessage(.inputChannelReady(sessionID: "original"))
    #expect(!original.sent.contains(inputReady))
    peer.onInput?(.opened)
    peer.onInput?(.opened)
    try #require(await waitFor(loopbackHangLimit) { original.sent.last == inputReady })
    #expect(original.sent.filter { $0 == inputReady }.count == 1)
    await peer.onPathChange?(.direct)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    #expect(controller.state == .direct)
    #expect(!peer.closed)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.5, y: 0.5)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    #expect(peer.inputSent.map(\.action) == [.down(.left, 1, point)])
    if endsWhileOffline {
        await controller.disconnect()
        #expect(controller.state == .disconnected(.peerEnded))
        #expect(peer.closed)
    }

    clock.advance(to: .milliseconds(999))
    await Task.yield()
    #expect(restored.sent.isEmpty)
    clock.advance(to: 1)
    try await restored.waitForRegistration()
    let recovery = try #require(restored.sent.first?.sessionResume)
    #expect(recovery.sessionID == "original")
    #expect(recovery.peerInstallationID == "mini-1")
    try await restored.deliver(list)
    if endsWhileOffline {
        #expect(recovery.endReason == .peerEnded)
        #expect(restored.requestedHosts.isEmpty)
        return
    }
    #expect(recovery.elapsedSeconds == 1)
    #expect(controller.serverStatus == .connected("server"))
    #expect(controller.state == .direct)
    #expect(!peer.closed)
    #expect(restored.requestedHosts.isEmpty)
    try await restored.deliver(SignalingMessage(.inputChannelProbe(sessionID: "original")))
    #expect(restored.sent.last == inputReady)
    await controller.disconnect()
    #expect(restored.sent.last?.payload == .sessionEnded(sessionID: "original", reason: .peerEnded))
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func lateSharedDisplayChangeEndsTheInterruptedSession(peerFailed: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    let peer = AnswerPeer()
    var connections = [original, restored].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        original.finish()
        restored.finish()
    }

    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(list)
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    peer.onInput?(.closed)
    clock.advance(to: 1)
    try await restored.waitForRegistration()
    #expect(restored.sent.first?.sessionResume == SessionResume())
    try await restored.deliver(list)

    if peerFailed {
        await peer.onPathChange?(.failed)
        #expect(controller.state == .reconnecting)
    }
    try await restored.deliver(SignalingMessage(.sessionEnded(sessionID: "original", reason: .sharedDisplayChanged)))
    #expect(controller.state == .disconnected(.sharedDisplayChanged))
    #expect(peer.closed)
    clock.advance(to: 60)
    await Task.yield()
    #expect(restored.requestedHosts.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func removingTheControllerEndsThePeerBeforeSignalingRetries() async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    let peer = AnswerPeer()
    var connections = [original, restored].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let list = SignalingMessage(.deviceList([host]))
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        original.finish()
        restored.finish()
    }

    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(list)
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "removed", iceServers: [])))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.finish(throwing: .deviceRemoved)

    try #require(await waitFor(loopbackHangLimit) { peer.closed })
    #expect(controller.state == .disconnected(.controllerDisconnected))
    #expect(controller.serverStatus == .reconnecting)
    clock.advance(to: 1)
    try await restored.waitForRegistration()
    #expect(restored.sent.first?.sessionResume == SessionResume())
    try await restored.deliver(list)
    #expect(restored.requestedHosts.isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func mediaFailureDuringSignalingRecoveryRestoresSessionOrStopsWhenToldToSignIn(toldToSignIn: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let replacement = FakeSignalingConnection()
    let oldPeer = AnswerPeer()
    let newPeer = AnswerPeer()
    let keyboard = FakeKeyboardTap()
    var connections = [original, replacement]
    var peers = [oldPeer, newPeer]
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        access: FakeControllerPermissionAccess(),
        makeConnection: { _ in connections.isEmpty ? nil : connections.removeFirst() }, keyboard: keyboard,
        now: { clock.now }, sleepUntil: clock.sleep
    )
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    defer {
        original.finish()
        replacement.finish()
    }
    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "old", iceServers: [])))
    controller.setSessionWindowFocused(true)
    controller.setSessionPictureReady(true)
    oldPeer.onInput?(.opened)
    try #require(controller.keyboardCaptureActive)
    controller.setKeyboardCapture(false)
    controller.setClipboardSyncEnabled(false)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    await oldPeer.onPathChange?(.failed)
    #expect(controller.state == .reconnecting)
    #expect(oldPeer.closed)
    #expect(!keyboard.key("KeyA"))

    clock.advance(to: 1)
    try await replacement.waitForRegistration()
    #expect(replacement.sent == [ControllerSignaling.registration(name: "MacBook", installationID: "install-1")])
    if toldToSignIn {
        replacement.finish(throwing: .accountRequired)
        try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.accountRequired) })
        #expect(!controller.state.active)
        clock.advance(to: 60)
        await Task.yield()
        #expect(replacement.sent.count == 1)
        return
    }

    try await replacement.deliver(SignalingMessage(.deviceList([host])))
    let request = SignalingMessage(.sessionRequest(hostInstallationID: host.installationID, reconnecting: true))
    try #require(await waitFor(loopbackHangLimit) { replacement.sent.last == request })
    try await replacement.deliver(SignalingMessage(.sessionStarted(sessionID: "new", iceServers: [])))
    clock.advance(to: 2)
    newPeer.isPointerChannelOpen = true
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.5, y: 0.5)
    controller.mouse(.move, at: point, in: picture)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    controller.displayFrame()
    controller.releaseInput()
    #expect(newPeer.inputAttempts.isEmpty)
    #expect(newPeer.pointerSent.isEmpty)

    newPeer.rejectedAction = .releaseAll
    newPeer.onInput?(.opened)
    await newPeer.onPathChange?(.relay)
    #expect(newPeer.inputAttempts.isEmpty)
    controller.setSessionPictureReady(true)
    #expect(newPeer.inputAttempts.map(\.action) == [.releaseAll])
    #expect(controller.state == .relay)
    #expect(!controller.keyboardCaptureAvailable)
    controller.mouse(.move, at: point, in: picture)
    controller.displayFrame()
    #expect(newPeer.pointerSent.isEmpty)
    newPeer.rejectedAction = nil
    try #require(await waitFor(loopbackHangLimit) { controller.keyboardCaptureAvailable })
    #expect(controller.sessionHostID == host.installationID)
    #expect(controller.keyboardCaptureAvailable)
    #expect(!controller.keyboardCaptureActive)
    #expect(!controller.clipboardSyncEnabled)
    controller.mouse(.up(.left, 1), at: point, in: picture)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    #expect(newPeer.inputSent.map(\.action) == [.releaseAll, .down(.left, 1, point)])
    #expect(newPeer.pointerSent.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aBriefICEDisconnectionRecoversBeforeRetrying() async throws {
    let clock = ReconnectClock()
    var logs: [String] = []
    let fixture = try await ControllerFixture(
        now: { clock.now }, sleepUntil: clock.sleep, logSessionReconnect: { logs.append($0) }
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.direct)
    let connectivityChanged = try #require(fixture.peer.onICEConnectivityChange)

    connectivityChanged(.disconnected)
    #expect(fixture.controller.isNetworkUnstable)
    clock.advance(to: 9)
    await Task.yield()
    #expect(fixture.controller.state == .direct)
    connectivityChanged(.restored)
    #expect(!fixture.controller.isNetworkUnstable)
    clock.advance(to: 10)
    await Task.yield()
    #expect(fixture.controller.state == .direct)
    #expect(!fixture.peer.closed)
    #expect(logs.isEmpty)

    connectivityChanged(.disconnected)
    clock.advance(to: 15)
    connectivityChanged(.disconnected)
    clock.advance(to: .milliseconds(19_999))
    await Task.yield()
    #expect(fixture.controller.state == .direct)
    clock.advance(to: 20)
    try #require(await waitFor(loopbackHangLimit) { fixture.controller.state == .reconnecting })
    #expect(fixture.peer.closed)
    #expect(!fixture.controller.isNetworkUnstable)
    #expect(logs == ["Session reconnect reason=iceDisconnectedTimeout elapsed=\(Duration.seconds(20))"])
}

@Test(.timeLimit(.minutes(1)), arguments: [(PeerPath.failed, "peerFailed"), (.iceFailed, "iceFailed"),
                                         (.networkPathChanged, "networkPathChanged")])
@MainActor func failuresAndInterfaceChangesBypassTheICEGrace(path: PeerPath, reason: String) async throws {
    let clock = ReconnectClock()
    var logs: [String] = []
    let fixture = try await ControllerFixture(
        now: { clock.now }, sleepUntil: clock.sleep, logSessionReconnect: { logs.append($0) }
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let iceChanged = try #require(fixture.peer.onICEConnectivityChange)
    iceChanged(.disconnected)
    clock.advance(to: 2)

    await fixture.peer.onPathChange?(path)
    #expect(fixture.controller.state == .reconnecting)
    #expect(fixture.peer.closed)
    #expect(!fixture.controller.isNetworkUnstable)
    #expect(logs == ["Session reconnect reason=\(reason) elapsed=\(Duration.seconds(2))"])
    iceChanged(.restored)
    #expect(fixture.controller.state == .reconnecting)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func userDisconnectAndWindowCloseCancelReconnect(closeWindow: Bool) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    try #require(fixture.controller.state == .reconnecting)
    if closeWindow {
        fixture.controller.sessionWindowClosed()
    } else {
        await fixture.controller.disconnect()
    }
    clock.advance(to: 60)
    await Task.yield()
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 1)
    try #require(await fixture.controller.requestSession(with: fixture.host))
    let latestRequest = fixture.connection.sent.last { $0.kind == .sessionRequest }
    #expect(latestRequest?.payload == .sessionRequest(hostInstallationID: fixture.host.installationID))
}

@Test(.timeLimit(.minutes(1)), arguments: [DisconnectReason.hostBusy, .hostPermissionsMissing])
@MainActor func hostRefusalStopsReconnect(reason: DisconnectReason) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) {
        fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2
    })
    if reason == .hostBusy {
        try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: reason)))
    } else {
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "retry", iceServers: [])))
        try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "retry", reason: reason)))
    }
    clock.advance(to: 60)
    await Task.yield()
    #expect(fixture.controller.state == .disconnected(reason))
    #expect(fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2)
}

@Test(.timeLimit(.minutes(1))) @MainActor func stalledReconnectRequestDoesNotExtendTheDeadline() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    let hold = AsyncStream.makeStream(of: Void.self)
    defer {
        hold.continuation.finish()
        fixture.connection.finish()
    }
    try await fixture.startSession(openInput: true)
    fixture.connection.forward = { message in
        guard message.kind == .sessionRequest else { return }
        for await _ in hold.stream { break }
    }
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) {
        fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2
    })
    clock.advance(to: 60)
    try #require(await waitFor(loopbackHangLimit) { !fixture.controller.state.active })
    #expect(fixture.controller.state == .disconnected(.reconnectTimedOut))
    #expect(fixture.controller.sessionHostID == nil)
    clock.advance(to: 90)
    await Task.yield()
    #expect(fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2)
}

/// What the Go service sends to start a session.
private func goSessionStart(_ id: String, iceServers: [ICEServer] = []) -> SignalingMessage {
    SignalingMessage(.sessionStarted(sessionID: id, iceServers: iceServers))
}

/// Whether the controller logged `message` since `date`, as a diagnostics export reads the log.
/// Tests run in parallel, so other sessions' lines may arrive first.
private func loggedSession(_ message: String, since date: Date) async throws -> Bool {
    let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", "com.dkeepersun.macdesktop.controller", "session")
    for _ in 0..<50 {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        if try store.getEntries(at: store.position(date: date), matching: predicate)
            .contains(where: { ($0 as? OSLogEntryLog)?.composedMessage == message }) { return true }
        try await Task.sleep(for: .milliseconds(100))
    }
    return false
}

private extension FakeSignalingConnection {
    /// Reasons the App derives itself never reach the Go service.
    var sentEndReasons: [DisconnectReason] {
        sent.compactMap { if case let .sessionEnded(_, reason) = $0.payload { reason } else { nil } }
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func controllerNamesTheRelayWhenICEFailsBeforeTheSessionIsEstablished(issuesRelay: Bool) async throws {
    let since = Date.now
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let relay = [ICEServer(urls: ["turns:relay.example.test:5349?transport=tcp"], username: "u", credential: "c")]
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(goSessionStart("session-1", iceServers: issuesRelay ? relay : []))
    await fixture.peer.onPathChange?(.iceFailed)

    let reason: DisconnectReason = issuesRelay ? .relayUnreachable : .relayNotConfigured
    #expect(fixture.controller.state == .disconnected(reason))
    #expect(fixture.controller.state.label == (issuesRelay
        ? "已断开（无法建立连接：直连不通，也连不上 TURN 中继）"
        : "已断开（无法建立连接：直连不通，Go 服务没有配置 TURN 中继）"))
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.sentEndReasons == [reason] })
    #expect(try await loggedSession("Session ended reason=\(reason.rawValue)", since: since))
}

@Test(.timeLimit(.minutes(1))) @MainActor func iceFailureOfAnEstablishedSessionStillReconnects() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    let relay = [ICEServer(urls: ["turn:relay.example.test:3478"], username: "u", credential: "c")]
    try await fixture.connection.deliver(goSessionStart("session-1", iceServers: relay))
    fixture.peer.onInput?(.opened)
    await fixture.peer.onPathChange?(.iceFailed)
    #expect(fixture.controller.state == .reconnecting)
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerShowsTheRelayReasonTheHostReports() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(goSessionStart("session-1"))
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .relayNotConfigured)))
    #expect(fixture.controller.state == .disconnected(.relayNotConfigured))
    #expect(fixture.controller.hosts == [fixture.host])
}

@Test(.timeLimit(.minutes(1))) @MainActor func relayReasonOfAReconnectAttemptKeepsReconnecting() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.requestedHosts.count == 2 })
    try await fixture.connection.deliver(goSessionStart("attempt-1"))

    // Neither the replacement nor the original session failing on the relay ends the 60-second budget.
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "attempt-1", reason: .relayUnreachable)))
    #expect(fixture.controller.state == .reconnecting)
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .relayNotConfigured)))
    #expect(fixture.controller.state == .reconnecting)
}

@Test(.timeLimit(.minutes(1))) @MainActor func reconnectDeadlineNamesTheMacMiniWhenItWentOffline() async throws {
    let since = Date.now
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    let offline = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([offline])))

    clock.advance(to: 60)
    try #require(await waitFor(loopbackHangLimit) { !fixture.controller.state.active })
    #expect(fixture.controller.state == .disconnected(.hostOffline))
    #expect(fixture.controller.state.label == "已断开（Mac mini 已离线，可能已休眠或断网）")
    #expect(fixture.connection.sentEndReasons.allSatisfy { $0 == .networkInterrupted })
    #expect(try await loggedSession("Session ended reason=hostOffline", since: since))
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionRequestThatCannotReachTheGoServiceSaysSo() async throws {
    struct WriteFailed: Error {}
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    fixture.connection.forward = { message in
        if message.kind == .sessionRequest { throw WriteFailed() }
    }
    await #expect(throws: WriteFailed.self) { try await fixture.controller.requestSession(with: fixture.host) }
    #expect(fixture.controller.state == .disconnected(.serverUnreachable))
    #expect(fixture.controller.state.label == "已断开（连不上 Go 服务，请检查本机网络）")
}

@Test(.timeLimit(.minutes(1))) @MainActor func recoveredReconnectLogsHowLongItTook() async throws {
    let clock = ReconnectClock()
    var logs: [String] = []
    let fixture = try await ControllerFixture(
        now: { clock.now }, sleepUntil: clock.sleep, logSessionReconnect: { logs.append($0) }
    )
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    clock.advance(to: .milliseconds(500))
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: .milliseconds(1_500))
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.requestedHosts.count == 2 })
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "attempt-1", iceServers: [])))
    clock.advance(to: .milliseconds(3_000))
    fixture.controller.setSessionPictureReady(true)
    #expect(fixture.controller.reconnectStartedAt == nil)
    #expect(logs.last == "Session reconnect recovered after=2.5s")
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func hostListRecoversWithoutRestartingTheEndedSession(timesOut: Bool) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let lastAttempt = FakeSignalingConnection()
    let offlineListConnection = FakeSignalingConnection()
    let onlineListConnection = FakeSignalingConnection()
    let peer = AnswerPeer()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    var connections = [original, lastAttempt, offlineListConnection, onlineListConnection]
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        access: FakeControllerPermissionAccess(),
        makeConnection: { _ in connections.isEmpty ? nil : connections.removeFirst() },
        keyboard: FakeKeyboardTap(), now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        for connection in [original, lastAttempt, offlineListConnection, onlineListConnection] { connection.finish() }
    }

    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(SignalingMessage(.deviceList([host])))
    let requested = try await controller.requestSession(with: host)
    try #require(requested)
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "old", iceServers: [])))
    controller.setSessionPictureReady(true)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.state == .reconnecting })

    clock.advance(to: 1)
    try await lastAttempt.waitForRegistration()
    lastAttempt.finish()
    try #require(await waitFor(loopbackHangLimit) { lastAttempt.ended })
    if timesOut {
        clock.advance(to: 60)
    } else {
        await controller.disconnect()
    }
    try #require(await waitFor(loopbackHangLimit) { !controller.state.active })
    #expect(controller.state == .disconnected(timesOut ? .serverUnreachable : .peerEnded))

    try #require(await waitFor(loopbackHangLimit) { offlineListConnection.sent.first?.kind == .registerController })
    offlineListConnection.finish()
    try #require(await waitFor(loopbackHangLimit) { offlineListConnection.ended })
    clock.advance(to: 90)
    try #require(await waitFor(loopbackHangLimit) { onlineListConnection.sent.first?.kind == .registerController })
    try await onlineListConnection.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.hosts == [host])
    #expect(!controller.state.active)
    #expect(onlineListConnection.sent.map(\.kind) == [.registerController])
    #expect(try await controller.requestSession(with: host))
}

@Test(.timeLimit(.minutes(1)), arguments: [DisconnectReason?.some(.peerEnded), .hostDisconnected, .hostEndedSession, nil])
@MainActor func hostTerminationStopsReconnect(acceptedEndReason: DisconnectReason?) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) {
        fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2
    })
    if let acceptedEndReason {
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "retry", iceServers: [])))
        try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "retry", reason: acceptedEndReason)))
    } else {
        try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostEndedSession)))
    }

    let reason = acceptedEndReason ?? .hostEndedSession
    #expect(fixture.controller.state == .disconnected(reason))
    if reason == .hostEndedSession { #expect(fixture.controller.state.label == "Mac mini 上有人断开了会话") }
    clock.advance(to: 60)
    await Task.yield()
    #expect(fixture.connection.sent.filter { $0.kind == .sessionRequest }.count == 2)
    #expect(fixture.connection.sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .networkInterrupted)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func duplicateWebRTCFailuresEndControllerSessionOnce() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let reportPath = try #require(fixture.peer.onPathChange)
    await reportPath(.direct)
    #expect(fixture.controller.state == .direct)

    let overallFailure = Task { await reportPath(.failed) }
    await reportPath(.failed)
    await overallFailure.value
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.peer.closed)
    #expect(fixture.connection.sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .networkInterrupted)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingWindowBeforeSessionStartEndsLateSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    await fixture.controller.disconnect()
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "late", iceServers: [])))
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "late", reason: .peerEnded)))
    try #require(await fixture.controller.requestSession(with: fixture.host))
}

private enum OfflineSessionEnd: CaseIterable { case closeWindow, disconnect, quit }

@Test(.timeLimit(.minutes(1)), arguments: OfflineSessionEnd.allCases)
@MainActor private func endingTheSessionWhileSignalingIsDownTellsTheHostOverInput(end: OfflineSessionEnd) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    let peer = AnswerPeer()
    var connections = [original, restored].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        original.finish()
        restored.finish()
    }
    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    try #require(controller.state == .direct)
    peer.forwardInput = { [weak peer] message in
        guard message.action == .releaseAll else { return }
        peer?.onInput?(.message(echo(for: message)))
    }
    // The host closes its peer once it ends the session.
    peer.afterSessionEnd = { [weak peer] in peer?.onInput?(.closed) }

    switch end {
    case .closeWindow: controller.sessionWindowClosed()
    case .disconnect: await controller.disconnect()
    case .quit: _ = await controller.shutdown(afterLastWindowClosed: false)
    }

    #expect(peer.closed)
    switch end {
    case .closeWindow, .disconnect:
        #expect(peer.sessionEndsSent == [[]])
        #expect(controller.state == .disconnected(.peerEnded))
    case .quit:
        // Quitting waits for the host to execute the release before it sends the notice.
        #expect(peer.sessionEndsSent == [[.releaseAll]])
        #expect(controller.state == .disconnected(.controllerDisconnected))
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func quittingClosesThePeerOnceTheHostEndsTheSessionOrAfterAShortWait(hostCloses: Bool) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    fixture.peer.forwardInput = { [weak peer = fixture.peer] message in
        guard message.action == .releaseAll else { return }
        peer?.onInput?(.message(echo(for: message)))
    }
    let shutdown = Task { await fixture.controller.shutdown(afterLastWindowClosed: true) }
    try #require(try await waitFor(loopbackHangLimit) { !fixture.peer.sessionEndsSent.isEmpty })
    await mainQueueTurn(afterMilliseconds: 25)
    // Keeping the peer open lets SCTP retransmit a lost notice.
    #expect(!fixture.peer.closed)
    if hostCloses {
        fixture.peer.onInput?(.closed)
    } else {
        // A host that does not answer never closes its peer.
        clock.advance(to: .milliseconds(299))
        await mainQueueTurn(afterMilliseconds: 25)
        #expect(!fixture.peer.closed)
        clock.advance(to: .milliseconds(300))
    }
    _ = await shutdown.value
    #expect(fixture.peer.closed)
}

private enum HostSessionEnd: CaseIterable {
    case disconnectFromMenu, quitOrSignOut, unknownReason, disconnectDuringReconnect, quitDuringReconnect

    var duringReconnect: Bool { self == .disconnectDuringReconnect || self == .quitDuringReconnect }

    /// What the host puts in its notice, and what the controller then shows.
    var notice: (sent: DisconnectReason, shown: DisconnectReason) {
        switch self {
        // Someone disconnected it on the Mac mini (DKS-541).
        case .disconnectFromMenu, .disconnectDuringReconnect: (.peerEnded, .hostEndedSession)
        case .quitOrSignOut, .quitDuringReconnect: (.hostDisconnected, .hostDisconnected)
        case .unknownReason: (.other, .hostEndedSession)
        }
    }
}

@Test(.timeLimit(.minutes(1)), arguments: HostSessionEnd.allCases)
@MainActor private func hostEndingTheSessionOverInputWhileSignalingIsDownEndsItWithoutReconnecting(
    end: HostSessionEnd
) async throws {
    let clock = ReconnectClock()
    let original = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    let peer = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [peer, replacement]
    var connections = [original, restored].makeIterator()
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { _ in connections.next() }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer {
        original.finish()
        restored.finish()
    }
    controller.connect(to: "server")
    try await original.waitForRegistration()
    try await original.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)

    var ending = (peer: peer, sessionID: "original")
    if end.duringReconnect {
        // The replacement's input opened, its first frame has not arrived yet.
        await peer.onPathChange?(.failed)
        clock.advance(to: 1)
        try #require(await waitFor(loopbackHangLimit) { original.requestedHosts.count == 2 })
        try await original.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
        replacement.onInput?(.opened)
        try #require(controller.state == .reconnecting)
        ending = (replacement, "replacement")
    }
    original.finish()
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
    let sentBefore = original.sent

    let input = try #require(ending.peer.onInput)
    input(.sessionEnded(end.notice.sent))
    // The host closes its peer right after the notice.
    input(.closed)
    input(.sessionEnded(end.notice.sent))
    await ending.peer.onPathChange?(.failed)

    #expect(controller.state == .disconnected(end.notice.shown))
    #expect(controller.reconnectStartedAt == nil)
    #expect(ending.peer.closed)
    clock.advance(to: 61)
    await mainQueueTurn(afterMilliseconds: 25)
    #expect(controller.state == .disconnected(end.notice.shown))
    #expect(original.sent == sentBefore)
    // Signaling comes back for the host list and reports the end, without asking for the session again.
    try #require(await waitFor(loopbackHangLimit) { restored.sent.first?.kind == .registerController })
    #expect(restored.sent.first?.sessionResume == SessionResume(
        sessionID: ending.sessionID, peerInstallationID: host.installationID, endReason: .peerEnded
    ))
    try await restored.deliver(SignalingMessage(.deviceList([host])))
    #expect(restored.requestedHosts.isEmpty)
    #expect(controller.state == .disconnected(end.notice.shown))
}

@Test(.timeLimit(.minutes(1)))
@MainActor func hostEndingTheSessionOverInputIsReportedToTheGoServiceRightAway() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.direct)

    fixture.peer.onInput?(.sessionEnded(.hostDisconnected))
    #expect(fixture.controller.state == .disconnected(.hostDisconnected))
    let end = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
    try #require(await waitFor(loopbackHangLimit) { fixture.connection.sent.last == end })
    // The Go service's copy of the host's own report arrives later and changes nothing.
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    #expect(fixture.controller.state == .disconnected(.hostDisconnected))
    #expect(fixture.connection.sent.filter { $0.kind == .sessionEnded } == [end])
}

/// DKS-541: the windows say who ended the session. Closing the window of a session the host already ended does
/// not make it the user's.
@Test(.timeLimit(.minutes(1)))
@MainActor func theWindowsSayWhoEndedTheSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.direct)
    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    #expect(fixture.controller.state == .disconnected(.hostEndedSession))
    #expect(fixture.controller.stateLabel == "Mac mini 上有人断开了会话")
    fixture.controller.sessionWindowClosed()
    #expect(fixture.controller.stateLabel == "Mac mini 上有人断开了会话")

    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    #expect(fixture.controller.state.active)
    #expect(fixture.controller.stateLabel == fixture.controller.state.label)
    await fixture.controller.disconnect()
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.controller.stateLabel == "你断开了会话")
}

@Test(.timeLimit(.minutes(1)))
@MainActor func endNoticeFromThePeerOfAnEarlierSessionLeavesTheReplacementReconnecting() async throws {
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { _ in connection }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    original.onInput?(.opened)
    await original.onPathChange?(.direct)
    let originalInput = try #require(original.onInput)

    // A network failure without a notice still reconnects.
    originalInput(.closed)
    await original.onPathChange?(.failed)
    #expect(controller.state == .reconnecting)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    replacement.onInput?(.opened)

    originalInput(.sessionEnded(.peerEnded))
    #expect(controller.state == .reconnecting)
    #expect(!replacement.closed)
    controller.setSessionPictureReady(true)
    await replacement.onPathChange?(.direct)
    #expect(controller.state == .direct)
}

private enum NoSessionEndNotice: CaseIterable { case iceBlip, peerFails, quitBeforeInputOpens }

@Test(.timeLimit(.minutes(1)), arguments: NoSessionEndNotice.allCases)
@MainActor private func onlyAnEndTheUserChoseTellsTheHostOverInput(event: NoSessionEndNotice) async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: event != .quitBeforeInputOpens)
    await fixture.peer.onPathChange?(.direct)

    switch event {
    case .iceBlip:
        fixture.peer.onICEConnectivityChange?(.disconnected)
        clock.advance(to: 9)
        fixture.peer.onICEConnectivityChange?(.restored)
        #expect(fixture.controller.state == .direct)
        #expect(!fixture.peer.closed)
    case .peerFails:
        await fixture.peer.onPathChange?(.failed)
        #expect(fixture.controller.state == .reconnecting)
        #expect(fixture.peer.closed)
    case .quitBeforeInputOpens:
        _ = await fixture.controller.shutdown(afterLastWindowClosed: false)
        #expect(fixture.peer.closed)
    }
    #expect(fixture.peer.sessionEndsSent.isEmpty)
}

private enum ShutdownReleaseDelivery: CaseIterable { case immediate, rejected }

@Test(.timeLimit(.minutes(1)), arguments: ShutdownReleaseDelivery.allCases)
@MainActor private func quittingReleasesInputBeforeClosingPeerAndSignaling(delivery: ShutdownReleaseDelivery) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    if delivery == .rejected { fixture.peer.rejectedAction = .releaseAll }
    fixture.peer.forwardInput = { [weak peer = fixture.peer] message in
        guard message.action == .releaseAll else { return }
        #expect(peer?.closed == false)
        peer?.onInput?(.message(echo(for: message)))
    }
    var signalingClosed = false
    fixture.connection.onClose = { [peer = fixture.peer, weak connection = fixture.connection] in
        #expect(peer.closed)
        #expect(peer.inputAttempts.contains { $0.action == .releaseAll })
        #expect(connection?.sent.last?.payload == .sessionEnded(sessionID: "session-1", reason: .peerEnded))
        signalingClosed = true
    }

    _ = await fixture.controller.shutdown(afterLastWindowClosed: true)

    #expect(signalingClosed)
    #expect(fixture.peer.inputSent.map(\.action) == (delivery == .rejected ? [] : [.releaseAll]))
}

private enum QueuedShutdownRelease: CaseIterable { case echoed, timesOut, channelCloses }

/// Resumes on a later turn of the main queue. A sleeping task wakes through the cooperative thread pool,
/// which a loaded machine can starve past the engine's real-clock deadlines; the main queue keeps this
/// wait ordered before any deadline that expires later.
@MainActor private func mainQueueTurn(afterMilliseconds delay: Int = 0) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { continuation.resume() }
    }
}

@Test(.timeLimit(.minutes(1)), arguments: QueuedShutdownRelease.allCases)
@MainActor private func quittingWaitsForTheQueuedRelease(outcome: QueuedShutdownRelease) async throws {
    // Both shutdown waits run on this clock: 500 ms for the echo of the release, then 300 ms for the host
    // to end the session.
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    var signalingClosed = false
    fixture.connection.onClose = { signalingClosed = true }
    var queuedRelease: InputMessage?
    fixture.peer.forwardInput = { if $0.action == .releaseAll { queuedRelease = $0 } }
    let shutdown = Task { await fixture.controller.shutdown(afterLastWindowClosed: true) }
    // Longer than the 500 ms in real time, so a wait that still followed the real clock would have ended.
    let pastRealReleaseDeadline = 600

    // Shutdown queues the release before its first suspension.
    await mainQueueTurn()
    let release = try #require(queuedRelease)
    #expect(!fixture.peer.closed)
    #expect(!signalingClosed)
    let releaseWaitEnded: Duration
    switch outcome {
    case .echoed:
        // Only the echo of the release ends the wait, never an echo of other input or a not-executed reply.
        fixture.peer.onInput?(.message(InputMessage(release.eventID + 1, .echo)))
        fixture.peer.onInput?(.message(InputMessage(release.eventID, .notExecuted)))
        clock.advance(to: .milliseconds(499))
        await mainQueueTurn(afterMilliseconds: pastRealReleaseDeadline)
        #expect(fixture.peer.sessionEndsSent.isEmpty)
        fixture.peer.onInput?(.message(echo(for: release)))
        releaseWaitEnded = .milliseconds(499)
    case .timesOut:
        clock.advance(to: .milliseconds(499))
        await mainQueueTurn(afterMilliseconds: pastRealReleaseDeadline)
        #expect(fixture.peer.sessionEndsSent.isEmpty)
        clock.advance(to: .milliseconds(500))
        releaseWaitEnded = .milliseconds(500)
    case .channelCloses:
        fixture.peer.onInput?(.closed)
        releaseWaitEnded = .zero
    }

    if outcome != .channelCloses {
        // Then quitting tells the host and waits up to 300 ms for its peer to close.
        try #require(await waitFor(loopbackHangLimit) { !fixture.peer.sessionEndsSent.isEmpty })
        #expect(fixture.peer.sessionEndsSent.count == 1)
        clock.advance(to: releaseWaitEnded + .milliseconds(299))
        await mainQueueTurn(afterMilliseconds: 25)
        #expect(!fixture.peer.closed)
        #expect(!signalingClosed)
        clock.advance(to: releaseWaitEnded + .milliseconds(300))
    }
    _ = await shutdown.value
    #expect(fixture.peer.closed)
    #expect(signalingClosed)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func reopeningAfterLastWindowCloseResumesOnlyAnOnlineHost(hostOnline: Bool) async throws {
    let previous = try await ControllerFixture()
    defer { previous.connection.finish() }
    try await previous.startSession(openInput: true)
    let hostID = await previous.controller.shutdown(afterLastWindowClosed: true)
    #expect(hostID == previous.host.installationID)

    let reopened = try await ControllerFixture(savedHostID: hostID, hostOnline: hostOnline)
    defer { reopened.connection.finish() }
    let request = SignalingMessage(.sessionRequest(hostInstallationID: previous.host.installationID))
    let requests = reopened.connection.sent.filter { $0.kind == .sessionRequest }
    #expect(requests == (hostOnline ? [request] : []))
    #expect(!reopened.controller.hasRestoredSessionWindowRequest)
    #expect(reopened.controller.state == (hostOnline ? .connecting : .idle))
    if hostOnline {
        try await reopened.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "resumed", iceServers: [])))
        #expect(reopened.controller.takeRestoredSessionWindowRequest())
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingTheLastWindowDuringReconnectDiscardsALateFirstFrame() async throws {
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { _ in connection }, now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { connection.finish() }

    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "original", iceServers: [])))
    controller.setSessionPictureReady(true)
    await original.onPathChange?(.failed)
    clock.advance(to: 1)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "replacement", iceServers: [])))
    await replacement.onPathChange?(.direct)
    try #require(controller.state == .reconnecting)

    controller.sessionWindowClosed()
    controller.setSessionPictureReady(true)
    #expect(controller.state == .disconnected(.peerEnded))
    #expect(replacement.closed)
    let hostID = await controller.shutdown(afterLastWindowClosed: true)
    #expect(hostID == nil)

    let reopened = try await ControllerFixture(savedHostID: hostID)
    defer { reopened.connection.finish() }
    #expect(reopened.connection.requestedHosts.isEmpty)
    #expect(reopened.controller.state == .idle)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func aFailedHostDoesNotReplaceTheLastEstablishedSession(selectsICEPath: Bool) async throws {
    let previous = try await ControllerFixture()
    defer { previous.connection.finish() }
    let unavailable = Device(role: .host, name: "第二台主机", installationID: "mini-2", online: true)
    try await previous.connection.deliver(SignalingMessage(.deviceList([previous.host, unavailable])))
    try await previous.startSession(openInput: true)
    await previous.peer.selectICEPair(.host, .host)
    try #require(previous.controller.state == .direct)
    try await previous.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
    try #require(await previous.controller.requestSession(with: unavailable))
    try await previous.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    if selectsICEPath {
        await previous.peer.selectICEPair(.relay, .host)
        try #require(previous.controller.state == .relay)
        await previous.peer.onPathChange?(.failed)
    } else {
        try await previous.connection.deliver(SignalingMessage(
            .sessionEnded(sessionID: "session-2", reason: .hostPermissionsMissing)
        ))
    }

    let hostID = await previous.controller.shutdown(afterLastWindowClosed: true)
    #expect(hostID == previous.host.installationID)

    let reopened = try await ControllerFixture(savedHostID: hostID)
    defer { reopened.connection.finish() }
    #expect(reopened.connection.sent.last == SignalingMessage(
        .sessionRequest(hostInstallationID: previous.host.installationID)
    ))
    try await reopened.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "resumed", iceServers: [])))
    #expect(reopened.controller.takeRestoredSessionWindowRequest())
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func reopeningAfterDisconnectOrAppQuitDoesNotResume(disconnectsBeforeClosing: Bool) async throws {
    let previous = try await ControllerFixture()
    defer { previous.connection.finish() }
    try await previous.startSession(openInput: true)
    if disconnectsBeforeClosing {
        await previous.controller.disconnect()
        #expect(!previous.connection.ended)
    }
    let hostID = await previous.controller.shutdown(afterLastWindowClosed: disconnectsBeforeClosing)
    #expect(hostID == nil)

    let reopened = try await ControllerFixture(savedHostID: hostID)
    defer { reopened.connection.finish() }
    #expect(!reopened.connection.sent.contains { $0.kind == .sessionRequest })
    #expect(!reopened.controller.hasRestoredSessionWindowRequest)
    #expect(reopened.controller.state == .idle)
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingTheHostListCanRetryTheLastHostOnAnotherLaunch() async throws {
    let offline = try await ControllerFixture(savedHostID: "mini-1", hostOnline: false)
    defer { offline.connection.finish() }
    #expect(offline.controller.state == .idle)
    let hostID = await offline.controller.shutdown(afterLastWindowClosed: true)
    #expect(hostID == offline.host.installationID)

    let online = try await ControllerFixture(savedHostID: hostID)
    defer { online.connection.finish() }
    #expect(online.connection.sent.last == SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")))
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingTheSessionThenImmediatelyClosingTheListDoesNotRestore() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller

    controller.sessionWindowClosed()
    #expect(controller.state == .disconnected(.peerEnded))
    #expect(fixture.peer.closed)
    #expect(!fixture.connection.ended)
    let hostID = await controller.shutdown(afterLastWindowClosed: true)
    #expect(hostID == nil)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func restartRequestsTheOriginalHostOnlyFromTheFirstDeviceList(hostOnline: Bool) async throws {
    let hostID = hostOnline ? "mini-1" : "offline-host"
    let fixture = try await ControllerFixture(resumeHostID: hostID)
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    let request = SignalingMessage(.sessionRequest(hostInstallationID: hostID))
    #expect(!controller.hasRestoredSessionWindowRequest)
    #expect(controller.sessionHostID == (hostOnline ? hostID : nil))
    #expect(controller.keyboardCaptureStatus == .sessionOnly)

    let host = Device(role: .host, name: "主机", installationID: hostID, online: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([host])))
    #expect(fixture.connection.sent.filter { $0.kind == .sessionRequest } == (hostOnline ? [request] : []))
    if hostOnline {
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restarted", iceServers: [])))
        #expect(controller.takeRestoredSessionWindowRequest())
        await controller.disconnect()
        #expect(controller.sessionHostID == nil)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostGoingOfflineDuringAutomaticRestoreKeepsControllerIdle() async throws {
    let fixture = try await ControllerFixture(resumeHostID: "mini-1")
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    let offline = SignalingMessage(.sessionRejected(reason: .hostDisconnected))
    #expect(fixture.connection.sent.last == SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")))

    try await fixture.connection.deliver(offline)
    let openingRequested = controller.hasRestoredSessionWindowRequest
    let restoredState = controller.state
    #expect(!openingRequested)
    #expect(restoredState == .idle)

    try #require(await controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(offline)
    #expect(controller.state == .disconnected(.hostDisconnected))
}

@Test(.timeLimit(.minutes(1))) @MainActor func onlineHostFailureDuringRestoreReportsTheDisconnectReason() async throws {
    let fixture = try await ControllerFixture(savedHostID: "mini-1")
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
    try #require(controller.hasRestoredSessionWindowRequest)

    try await fixture.connection.deliver(SignalingMessage(
        .sessionEnded(sessionID: "restored", reason: .networkInterrupted)
    ))

    #expect(controller.hosts == [fixture.host])
    #expect(controller.state == .disconnected(.networkInterrupted))
    #expect(!controller.takeRestoredSessionWindowRequest())
    #expect(fixture.peer.closed)

    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    #expect(controller.state == .disconnected(.networkInterrupted))
}

private enum RestoreWindowOpening: CaseIterable { case pending, automatic, manual }

@Test(.timeLimit(.minutes(1)), arguments: RestoreWindowOpening.allCases,
      [DisconnectReason.hostDisconnected, .networkInterrupted])
@MainActor private func offlineHostDuringRestoreReturnsToTheListWhenOpeningIsPending(
    opening: RestoreWindowOpening, reason: DisconnectReason
) async throws {
    let fixture = try await ControllerFixture(resumeHostID: "mini-1")
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    if opening == .manual { try #require(await controller.requestSession(with: fixture.host)) }
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
    #expect(controller.hasRestoredSessionWindowRequest == (opening != .manual))
    if opening == .automatic { try #require(controller.takeRestoredSessionWindowRequest()) }

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "restored", reason: reason)))
    let offlineHost = Device(role: .host, name: fixture.host.name, installationID: fixture.host.installationID, online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([offlineHost])))
    #expect(controller.hosts == [offlineHost])
    #expect(!controller.takeRestoredSessionWindowRequest())
    #expect(controller.state == (opening == .pending ? .idle : .disconnected(reason)))
    #expect(fixture.peer.closed)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func peerFailureBeforeSignalingEndsRestoreRespectsHostStatus(hostOnline: Bool) async throws {
    let fixture = try await ControllerFixture(savedHostID: "mini-1")
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
    try #require(controller.hasRestoredSessionWindowRequest)

    await fixture.peer.onPathChange?(.failed)
    #expect(controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.peer.closed)
    try await fixture.connection.deliver(SignalingMessage(
        .sessionEnded(sessionID: "restored", reason: .networkInterrupted)
    ))
    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    #expect(controller.state == .disconnected(.networkInterrupted))
    let host = Device(role: .host, name: fixture.host.name, installationID: fixture.host.installationID, online: hostOnline)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([host])))

    #expect(controller.hosts == [host])
    #expect(controller.state == (hostOnline ? .disconnected(.networkInterrupted) : .idle))
    #expect(!controller.takeRestoredSessionWindowRequest())
}

@Test(.timeLimit(.minutes(1))) @MainActor func accessibilityGrantStartsCaptureInTheExistingSession() async throws {
    let access = FakeControllerPermissionAccess(granted: false)
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, access: access)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    #expect(!controller.accessibilityGranted)
    #expect(controller.accessibilityActions == [.authorize, .resetAccessibility])
    #expect(!keyboard.key("KeyA"))

    controller.requestAccessibility()
    #expect(access.authorizationRequests == 1)
    #expect(access.settingsURLs == [PrivacySettings.accessibility.url])
    #expect(!controller.accessibilityGranted)
    #expect(controller.accessibilityActions == [.authorize, .resetAccessibility])
    controller.requestAccessibility()
    #expect(access.authorizationRequests == 2)
    #expect(access.settingsURLs == Array(repeating: PrivacySettings.accessibility.url, count: 2))

    access.accessibilityGranted = true
    try #require(await waitFor(loopbackHangLimit) { controller.keyboardCaptureActive })
    #expect(controller.accessibilityGranted)
    #expect(controller.accessibilityActions.isEmpty)
    #expect(keyboard.key("KeyA"))

    access.accessibilityGranted = false
    try #require(await waitFor(loopbackHangLimit) { !controller.accessibilityGranted })
    #expect(!controller.keyboardCaptureActive)
    #expect(controller.accessibilityActions == [.authorize, .resetAccessibility])
    #expect(!keyboard.key("KeyB"))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("KeyA")), InputMessage(2, .releaseAll)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerReauthorizesAfterResetAndOffersRestartIfCaptureStillFails() async throws {
    let keyboard = FakeKeyboardTap()
    keyboard.permitted = false
    let access = FakeControllerPermissionAccess()
    access.onReset = { [weak access] in access?.accessibilityGranted = false }
    let fixture = try await ControllerFixture(keyboard: keyboard, access: access)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    #expect(!controller.keyboardCaptureNeedsRestart)

    await controller.resetAccessibility()
    #expect(access.resets == 1)
    #expect(access.authorizationRequests == 1)
    #expect(access.settingsURLs == [PrivacySettings.accessibility.url])
    #expect(!controller.accessibilityGranted)
    #expect(!controller.keyboardCaptureNeedsRestart)

    access.accessibilityGranted = true
    try #require(await waitFor(loopbackHangLimit) { controller.keyboardCaptureNeedsRestart })
    #expect(controller.keyboardCaptureStatus == .captureFailed)
    #expect(controller.accessibilityActions == [.resetAccessibility])

    keyboard.permitted = true
    try #require(await waitFor(loopbackHangLimit) { controller.keyboardCaptureActive })
    #expect(!controller.keyboardCaptureNeedsRestart)
    #expect(controller.accessibilityActions.isEmpty)

    controller.setSessionWindowFocused(false)
    keyboard.permitted = false
    controller.setSessionWindowFocused(true)
    #expect(controller.keyboardCaptureStatus == .captureFailed)
    #expect(!controller.keyboardCaptureNeedsRestart)
    await controller.disconnect()
    #expect(controller.keyboardCaptureStatus == .sessionOnly)
    #expect(controller.accessibilityActions.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func missingAccessibilityAllowsSessionRequest() async throws {
    let fixture = try await ControllerFixture(access: FakeControllerPermissionAccess(granted: false))
    defer { fixture.connection.finish() }
    #expect(try await fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func missingAccessibilityPreventsTheTapButKeepsMouseInput() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard, access: FakeControllerPermissionAccess(granted: false))
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(!fixture.controller.keyboardCaptureAvailable)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    fixture.controller.mouse(.down(.left, 1), at: .zero, in: CGRect(x: 0, y: 0, width: 100, height: 100))
    #expect(fixture.peer.inputSent == [InputMessage(1, .down(.left, 1, .zero))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostPermissionDenialExplainsSessionEnd() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostAccessibilityMissing)))
    #expect(fixture.controller.hostPermissionError == "主机缺少辅助功能权限。请在 Mac mini 上打开主机窗口授权。")
}

@Test(.timeLimit(.minutes(1))) @MainActor func retryClearsPreviousHostPermissionError() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostAccessibilityMissing)))
    try #require(fixture.controller.hostPermissionError != nil)
    try await fixture.startSession()
    #expect(fixture.controller.hostPermissionError == nil)
}

@MainActor private final class GrantedHostPermissionAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    var accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func openSettings(_ url: URL) {}
    func resetAccessibility() async -> AccessibilityResetResult { .failed }
}

@Test(.timeLimit(.minutes(1)))
@MainActor func controllerShowsHostPermissionRejectionAndThenTheNextSessionEnd() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let access = GrantedHostPermissionAccess()
    access.accessibilityGranted = false
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: access, makePeer: { _, _ in BufferedHostPeer { _ in } }
    ) { message in
        if message.kind == .sessionEnded { try await fixture.connection.deliver(message) }
    }

    try await fixture.startSession()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    #expect(fixture.controller.state == .disconnected(.hostAccessibilityMissing))
    #expect(fixture.controller.state.label == "已断开（主机缺少辅助功能权限）")
    #expect(fixture.controller.hostPermissionError == "主机缺少辅助功能权限。请在 Mac mini 上打开主机窗口授权。")

    access.accessibilityGranted = true
    try #require(await fixture.controller.requestSession(with: fixture.host))
    let next = SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: []))
    try await fixture.connection.deliver(next)
    try await host.receive(next)
    #expect(fixture.controller.hostPermissionError == nil)
    await host.disconnect()
    // Only the Go service reports this end, with `peerEnded`: it does not say who ended the session.
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.controller.stateLabel == "会话已结束")
    #expect(fixture.controller.hostPermissionError == nil)
}

@Test(.timeLimit(.minutes(1)), arguments: HostCaptureInterruption.allCases)
@MainActor func hostCaptureInterruptionShowsItsReasonUntilCaptureRecovers(interruption: HostCaptureInterruption) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller
    #expect(controller.hostCaptureInterruption == nil)

    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: interruption)))
    #expect(controller.hostCaptureInterruption == interruption)
    #expect(controller.state.active)

    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil)))
    #expect(controller.hostCaptureInterruption == nil)
    #expect(controller.state.active)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostCaptureInterruptionClearsWhenTheSessionEnds() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: .screenLocked)))
    try #require(fixture.controller.hostCaptureInterruption == .screenLocked)

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
    #expect(fixture.controller.hostCaptureInterruption == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostDisplayChangeShowsWhileTheHostSwitchesAndClearsWithTheSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    let controller = fixture.controller

    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil, displayChange: .display)))
    #expect(controller.hostDisplayChange == .display)
    #expect(controller.hostCaptureInterruption == nil)
    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil)))
    #expect(controller.hostDisplayChange == nil)

    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil, displayChange: .resolution)))
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded)))
    #expect(controller.hostDisplayChange == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostCaptureStatusBeforeTheInputChannelOpensIsIgnored() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: .screenLocked)))
    #expect(fixture.controller.hostCaptureInterruption == nil)
}

// MARK: - Account sign-in (DKS-264)

/// The keychain stand-in: one credential, shared by "launches" of the controller in a test.
private final class ControllerCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?
    /// Simulates a keychain that cannot be read at launch.
    var failsToLoad = false

    var credential: StoredDeviceCredential? { lock.withLock { stored } }

    func load() -> StoredDeviceCredential? { lock.withLock { failsToLoad ? nil : stored } }

    func save(_ credential: StoredDeviceCredential) -> Bool {
        lock.withLock { stored = credential }
        return true
    }

    func clear() -> Bool {
        lock.withLock { stored = nil }
        return true
    }
}

/// Issues a new credential on every login, like the Go service.
private final class ControllerAccountService: AccountService, @unchecked Sendable {
    private let lock = NSLock()
    private var logins = 0
    private var signedIn: [String] = []

    var signIns: [String] { lock.withLock { signedIn } }

    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        guard device.role == .controller, device.installationID == "install-1" else { throw .invalidDevice }
        let number = lock.withLock {
            logins += 1
            signedIn.append(email)
            return logins
        }
        return SignedInAccount(account: Account(id: "ACCOUNT", email: email),
                               deviceCredential: "CREDENTIAL-\(number)")
    }
}

private let accountServer = "https://desktop.example:9443"
private let accountHost = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)

@MainActor private func makeControllerAccount(
    _ storage: ControllerCredentialStorage, service: ControllerAccountService = ControllerAccountService()
) -> AccountSignIn {
    AccountSignIn(device: AccountDevice(role: .controller, installationID: "install-1", name: "MacBook"),
                  serverAddress: accountServer, storage: storage, makeService: { _ in service })
}

@MainActor private func makeAccountController(
    _ account: AccountSignIn, clock: ReconnectClock = ReconnectClock(), peer: AnswerPeer = AnswerPeer(),
    fileTransfers: FileTransferConfiguration? = nil,
    connections: @escaping () -> FakeSignalingConnection?
) -> ControllerSessionEngine {
    ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { _ in connections() }, account: account, now: { clock.now }, sleepUntil: clock.sleep,
        clipboard: fileTransfers.map { _ in SessionTestClipboard() }, fileTransfers: fileTransfers
    )
}

@Test(.timeLimit(.minutes(1))) @MainActor func signedInControllerRegistersWithItsCredentialAndSeesItsHostsAfterARestart() async throws {
    let keychain = ControllerCredentialStorage()
    let firstLaunch = makeControllerAccount(keychain)
    await firstLaunch.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(keychain.credential?.credential == "CREDENTIAL-1")

    // A new launch finds the credential in the keychain and registers with it.
    let account = makeControllerAccount(keychain)
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let controller = makeAccountController(account) { connection }
    controller.connect(to: accountServer)
    try await connection.waitForRegistration()
    #expect(connection.sent == [ControllerSignaling.registration(
        name: "MacBook", installationID: "install-1", deviceCredential: "CREDENTIAL-1"
    )])
    #expect(connection.sent.first?.payload == .registerController(name: "MacBook", installationID: "install-1"))

    try await connection.deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.hosts == [accountHost])
    #expect(controller.serverStatus == .connected("desktop.example"))
    #expect(controller.startupPhase == .ready)
}

/// Signs in, connects, receives the host and starts a session on the first connection.
@MainActor private func signedInSession(
    _ keychain: ControllerCredentialStorage, clock: ReconnectClock, peer: AnswerPeer,
    fileTransfers: FileTransferConfiguration? = nil, nextConnection: FakeSignalingConnection? = nil
) async throws -> (ControllerSessionEngine, AccountSignIn, FakeSignalingConnection, () -> Int) {
    let account = makeControllerAccount(keychain)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let first = FakeSignalingConnection()
    var connections = 0
    let controller = makeAccountController(account, clock: clock, peer: peer, fileTransfers: fileTransfers) {
        connections += 1
        return connections == 1 ? first : nextConnection ?? FakeSignalingConnection()
    }
    controller.connect(to: accountServer)
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([accountHost])))
    try #require(await controller.requestSession(with: accountHost))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try #require(controller.state.active)
    return (controller, account, first, { connections })
}

private enum CredentialRejection: CaseIterable {
    case noTransfer, duringTransfer, afterHostEnds, afterUserClosesEndScreen
}

@Test(.timeLimit(.minutes(1)), arguments: CredentialRejection.allCases)
@MainActor private func rejectedCredentialEndsTheSessionAndAsksToSignInWithoutRetrying(
    _ rejection: CredentialRejection
) async throws {
    let keychain = ControllerCredentialStorage()
    let clock = ReconnectClock()
    let peer = AnswerPeer()
    let directory = try makeFileTransferTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: directory, owner: .controller))
    let replacement = FakeSignalingConnection()
    let (controller, account, connection, connections) = try await signedInSession(
        keychain, clock: clock, peer: peer, fileTransfers: files, nextConnection: replacement
    )
    defer {
        connection.finish()
        replacement.finish()
    }
    let transferringFiles = rejection != .noTransfer
    if transferringFiles {
        peer.onInput?(.opened)
        let channel = peer.clipboardChannel
        channel.open()
        try channel.acknowledgeClipboardPolicy()
        try channel.receive(TransferControl(.fileStart, id: UUID(), byteCount: 2, manifestByteCount: 128,
                                            itemCount: 2, revision: 1))
        try #require(controller.transferPresentation.activeFiles.count == 1)
    }

    let hostEndedFirst = rejection == .afterHostEnds || rejection == .afterUserClosesEndScreen
    let notice = "有 2 个文件或文件夹没有传完，请重新发送。"
    if hostEndedFirst {
        try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
        #expect(controller.sessionEndScreen?.detail?.contains(notice) == true)
        if rejection == .afterUserClosesEndScreen { controller.sessionWindowClosed() }
        connection.finish(throwing: .deviceRemoved)
        try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .reconnecting })
        clock.advance(to: 1)
        try await replacement.waitForRegistration()
        replacement.finish(throwing: .credentialRejected)
    } else {
        connection.finish(throwing: .credentialRejected)
    }
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.credentialRejected) })
    #expect(keychain.credential == nil)
    guard case let .signedOut(reason?) = account.state else {
        Issue.record("the sign-in should explain why it signed out: \(account.state)")
        return
    }
    #expect(controller.state == .disconnected(hostEndedFirst ? .hostDisconnected : .controllerDisconnected))
    #expect(peer.closed)
    #expect(controller.hosts.isEmpty)
    #expect(controller.startupPhase == .signIn)
    #expect(reason.contains(notice) == (transferringFiles && rejection != .afterUserClosesEndScreen))
    controller.sessionWindowClosed()
    #expect(account.state == .signedOut(reason: reason))
    #expect(controller.sessionEndScreen?.detail?.contains(notice) != true)

    // Reopening the main window must not retry and replace the explanation.
    controller.connect(to: accountServer)
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections() == (hostEndedFirst ? 2 : 1))
    #expect(controller.serverStatus == .failed(.credentialRejected))
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRefusedRegistrationWithoutTheCredentialKeepsTheKeychain() async throws {
    // The keychain holds a valid credential but cannot be read at launch, so the controller registers without it.
    // Should the Go service refuse that with 4007, the credential in the keychain was not the one refused.
    let keychain = ControllerCredentialStorage()
    await makeControllerAccount(keychain).signIn(email: "owner@example.com", password: "correct horse battery")
    keychain.failsToLoad = true
    let account = makeControllerAccount(keychain)
    let clock = ReconnectClock()
    var connections = 0
    let controller = makeAccountController(account, clock: clock) {
        connections += 1
        let refused = FakeSignalingConnection()
        refused.finish(throwing: .credentialRejected)
        return refused
    }
    controller.connect(to: accountServer)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.credentialRejected) })

    // Nothing was registered with a credential, so the one in the keychain is kept.
    #expect(keychain.credential?.credential == "CREDENTIAL-1")
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections == 1)
}

/// A controller without a credential is told by the Go service to sign in (D-10), the main window shows the sign-in,
/// and signing in connects it with the new credential.
@Test(.timeLimit(.minutes(1))) @MainActor func signingInReconnectsWithTheNewCredential() async throws {
    let account = makeControllerAccount(ControllerCredentialStorage())
    let clock = ReconnectClock()
    var sockets: [FakeSignalingConnection] = []
    let controller = makeAccountController(account, clock: clock) {
        let socket = FakeSignalingConnection()
        sockets.append(socket)
        return socket
    }
    defer { sockets.forEach { $0.finish() } }
    controller.connect(to: accountServer)
    try #require(await waitFor(loopbackHangLimit) { sockets.count == 1 })
    try await sockets[0].waitForRegistration()
    #expect(sockets[0].sent.first?.deviceCredential == nil)
    sockets[0].finish(throwing: .accountRequired)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.accountRequired) })
    #expect(controller.startupPhase == .signIn)
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(sockets.count == 1)

    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    try #require(await waitFor(loopbackHangLimit) { sockets.count == 2 })
    try await sockets[1].waitForRegistration()
    #expect(sockets[0].ended)
    #expect(sockets[1].sent == [ControllerSignaling.registration(
        name: "MacBook", installationID: "install-1", deviceCredential: "CREDENTIAL-1"
    )])
    try await sockets[1].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.hosts == [accountHost])
    #expect(controller.startupPhase == .ready)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutForgetsTheCredentialEndsTheSessionAndStaysOffline() async throws {
    let keychain = ControllerCredentialStorage()
    let clock = ReconnectClock()
    let peer = AnswerPeer()
    let (controller, account, connection, connections) = try await signedInSession(keychain, clock: clock, peer: peer)
    defer { connection.finish() }
    peer.onInput?(.opened)

    await controller.signOut()
    #expect(peer.sessionEndsSent == [[]])
    #expect(keychain.credential == nil)
    #expect(account.state == .signedOut(reason: nil))
    #expect(connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))))
    #expect(controller.state == .disconnected(.peerEnded))
    #expect(controller.stateLabel == "你断开了会话")
    #expect(peer.closed)
    try #require(await waitFor(loopbackHangLimit) { connection.ended })
    #expect(controller.serverStatus == .failed(.signedOut))
    #expect(controller.hosts.isEmpty)
    #expect(controller.startupPhase == .signIn)

    // It does not reconnect until the next sign-in.
    controller.connect(to: accountServer)
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections() == 1)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    try #require(await waitFor(loopbackHangLimit) { connections() == 2 })
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutDuringASessionReconnectStopsItWithoutRegisteringAgain() async throws {
    let keychain = ControllerCredentialStorage()
    let clock = ReconnectClock()
    let peer = AnswerPeer()
    let (controller, account, connection, connections) = try await signedInSession(keychain, clock: clock, peer: peer)
    defer { connection.finish() }
    peer.onInput?(.opened)
    await peer.onPathChange?(.failed)
    try #require(controller.state == .reconnecting)

    await controller.signOut()
    try #require(await waitFor(loopbackHangLimit) { connection.ended })
    #expect(controller.state == .disconnected(.peerEnded))
    #expect(controller.reconnectStartedAt == nil)
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections() == 1)
    #expect(controller.serverStatus == .failed(.signedOut))

    // Signing in again does not resume the old session.
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    try #require(await waitFor(loopbackHangLimit) { connections() == 2 })
    #expect(controller.state == .disconnected(.peerEnded))
}

@Test(.timeLimit(.minutes(1))) @MainActor func aCredentialFromTheOldGoServiceIsNotSentToTheNewAddress() async throws {
    let keychain = ControllerCredentialStorage()
    let account = makeControllerAccount(keychain)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let controller = makeAccountController(account) { connection }

    controller.connect(to: "https://other.example:9443")
    try await connection.waitForRegistration()
    #expect(connection.sent == [ControllerSignaling.registration(name: "MacBook", installationID: "install-1")])
    #expect(account.credential == nil)
    #expect(keychain.credential != nil, "the credential still works after switching back to its Go service")
}

@Test(.timeLimit(.minutes(1)), arguments: [accountServer, "https://other.example:9443"])
@MainActor func connectionTestSendsTheCredentialOnlyToItsGoService(address: String) async throws {
    let account = makeControllerAccount(ControllerCredentialStorage())
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let probe = FakeSignalingConnection()
    defer { probe.finish() }
    let controller = makeAccountController(account) { probe }
    let testing = Task { try await controller.testConnection(to: address, name: "MacBook") }
    try await probe.waitForRegistration()
    try await probe.deliver(SignalingMessage(.deviceList([])))
    try await testing.value

    let registration = try #require(probe.sent.first)
    #expect(registration.payload == .registerControllerTest(name: "MacBook", installationID: "install-1"))
    #expect(registration.deviceCredential == (address == accountServer ? "CREDENTIAL-1" : nil))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (true, SignalingExit.credentialRejected, ServerConnectionFailure.credentialRejected),
    (false, .accountRequired, .accountRequired),
])
@MainActor func connectionTestExplainsAccountRefusals(
    signedIn: Bool, exit: SignalingExit, expected: ServerConnectionFailure
) async throws {
    let keychain = ControllerCredentialStorage()
    let account = makeControllerAccount(keychain)
    if signedIn { await account.signIn(email: "owner@example.com", password: "correct horse battery") }
    let controller = makeAccountController(account) {
        let refused = FakeSignalingConnection()
        refused.finish(throwing: exit)
        return refused
    }
    await #expect(throws: expected) {
        try await controller.testConnection(to: accountServer, name: "MacBook")
    }
    #expect(keychain.credential?.credential == (signedIn ? "CREDENTIAL-1" : nil), "a connection test forgets nothing")
}

@Test(.timeLimit(.minutes(1))) @MainActor func removingTheControllerInTheAdminConsoleReturnsItToSignIn() async throws {
    let keychain = ControllerCredentialStorage()
    let account = makeControllerAccount(keychain)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let clock = ReconnectClock()
    let peer = AnswerPeer()
    let first = FakeSignalingConnection()
    let revoked = FakeSignalingConnection()
    revoked.finish(throwing: .credentialRejected)
    var sockets = [first, revoked].makeIterator()
    var connections = 0
    let controller = makeAccountController(account, clock: clock, peer: peer) {
        connections += 1
        return sockets.next()
    }
    controller.connect(to: accountServer)
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([accountHost])))
    try #require(await controller.requestSession(with: accountHost))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    // The Go service closes with 4005 and then refuses the revoked credential with 4007.
    first.finish(throwing: .deviceRemoved)
    try #require(await waitFor(loopbackHangLimit) { controller.state == .disconnected(.controllerDisconnected) })
    #expect(peer.closed)
    clock.advance(to: 8)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.credentialRejected) })
    #expect(revoked.sent.first?.deviceCredential == "CREDENTIAL-1")
    #expect(keychain.credential == nil)
    #expect(controller.startupPhase == .signIn)
    clock.advance(to: 120)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections == 2)
}

@Test @MainActor func theSignInFormOnlySignsInWithAnAccountFromTheAdmin() async {
    let keychain = ControllerCredentialStorage()
    let service = ControllerAccountService()
    let account = makeControllerAccount(keychain, service: service)
    var form = AccountSignInDraft()
    #expect(!form.canSubmit)
    form.email = " friend@example.com "
    #expect(!form.canSubmit)
    form.password = "friend password"
    #expect(form.canSubmit)
    // There is no registration: accounts are created by the admin, and the form says where to get one.
    #expect(AccountSignInForm.accountNote.contains("管理员"))
    await form.submit(to: account)
    #expect(service.signIns == ["friend@example.com"])
    #expect(keychain.credential?.credential == "CREDENTIAL-1")
    #expect(account.credential?.email == "friend@example.com")
}

@Test func credentialRegistrationMatchesTheSharedFixture() throws {
    let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in path.deletingLastPathComponent() }
    let fixture = try Data(contentsOf: repository.appending(path: "protocol/signaling/register-controller-credential.json"))
    let decoded = try JSONDecoder().decode(SignalingMessage.self, from: fixture)
    let registration = ControllerSignaling.registration(
        name: "MacBook", installationID: "controller-1", deviceCredential: "DEVICECREDENTIALISSUEDBYTHEGOSERVICE"
    )
    #expect(decoded.payload == registration.payload)
    #expect(decoded.deviceCredential == registration.deviceCredential)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registration)) as? [String: Any]
    #expect(encoded?["deviceCredential"] as? String == "DEVICECREDENTIALISSUEDBYTHEGOSERVICE")
}

// MARK: - Host state on the host cards (DKS-276)

@Test(.timeLimit(.minutes(1))) @MainActor func hostCardShowsWhatTheHostReportedUntilItClears() async throws {
    let connection = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connection }
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    func host(_ status: [HostStatus], inUseBy: DeviceReference? = nil, online: Bool = true) -> Device {
        Device(role: .host, name: "Mac mini", installationID: "mini-1", online: online, status: status, inUseBy: inUseBy)
    }
    func labels() -> [String] { controller.hosts.flatMap { controller.hostCardStatus(for: $0).map(\.label) } }

    for (status, label) in [
        (HostStatus.localUserActive, "有人在用"), (.screenLocked, "已锁屏"),
        (.screenRecordingMissing, "无法显示画面"), (.accessibilityMissing, "只能看"),
    ] {
        try await connection.deliver(SignalingMessage(.deviceList([host([status])])))
        #expect(labels() == [label])
    }
    try await connection.deliver(SignalingMessage(.deviceList([host([.inSession], inUseBy: DeviceReference(
        name: "MacBook Air", installationID: "controller-2"
    ))])))
    #expect(labels() == ["MacBook Air 正在使用"])
    // This controller's own session needs no warning on its own card.
    try await connection.deliver(SignalingMessage(.deviceList([host([.inSession], inUseBy: DeviceReference(
        name: "MacBook", installationID: "install-1"
    ))])))
    #expect(labels() == [])

    // Several at once: the one that matters most first, each with what to do about it.
    try await connection.deliver(SignalingMessage(.deviceList([host([.accessibilityMissing, .screenLocked])])))
    let card = controller.hostCardStatus(for: try #require(controller.hosts.first))
    #expect(card.map(\.label) == ["已锁屏", "只能看"])
    #expect(card.first?.hint == HostCaptureInterruption.screenLocked.fullGuidance)
    #expect(card.last?.hint.contains("辅助功能") == true)

    // Each label after a symbol of its own, so it does not rest on its colour alone (DKS-548 I2).
    try await connection.deliver(SignalingMessage(.deviceList([host(
        [.updating, .inSession, .screenRecordingMissing, .screenLocked, .accessibilityMissing, .localUserActive],
        inUseBy: DeviceReference(name: "MacBook Air", installationID: "controller-2")
    )])))
    let every = controller.hostCardStatus(for: try #require(controller.hosts.first))
    #expect(every.count == 6)
    #expect(Set(every.map(\.symbol)).count == every.count)
    for status in every {
        #expect(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil) != nil, "没有「\(status.symbol)」")
    }

    try await connection.deliver(SignalingMessage(.deviceList([host([])])))
    #expect(labels() == [])
    // A host with nothing to report, or one that went offline, shows only its online state.
    try await connection.deliver(SignalingMessage(.deviceList([host([.screenLocked], online: false)])))
    #expect(labels() == [])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostCardDropsInUseOnceTheHostNoLongerReportsASession() async throws {
    let connection = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connection }
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    let other = DeviceReference(name: "MacBook Air", installationID: "controller-2")

    // A Go service that still names the controller after the host reported its session over.
    try await connection.deliver(SignalingMessage(.deviceList([
        Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true, status: [], inUseBy: other),
    ])))
    let host = try #require(controller.hosts.first)
    #expect(controller.hostCardStatus(for: host).map(\.label) == [])
}

// MARK: - Share codes after signing in (DKS-508)

private let sharedHost = Device(role: .host, name: "Office Mac", installationID: "shared-1", online: true, shared: true)

/// The sign-in `connectedForShareCodes` makes: the first credential the fake account service issues.
private let firstShareCodeSignIn = StoredDeviceCredential(
    credential: "CREDENTIAL-1", accountID: "ACCOUNT", email: "guest@example.com", serverAddress: accountServer
)

@MainActor private func makeShareCodeController(
    _ account: AccountSignIn, codes: MemoryShareCodeStore<SharedHostCodes>, clock: ReconnectClock = ReconnectClock(),
    connections: @escaping () -> FakeSignalingConnection?
) -> ControllerSessionEngine {
    ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connections() }, account: account, now: { clock.now }, sleepUntil: clock.sleep,
        sharedHostCodes: codes
    )
}

/// Signs in, connects and receives the account's host list on the first connection.
@MainActor private func connectedForShareCodes(
    _ codes: MemoryShareCodeStore<SharedHostCodes>, connections: [FakeSignalingConnection],
    clock: ReconnectClock = ReconnectClock()
) async throws -> (ControllerSessionEngine, AccountSignIn) {
    let account = makeControllerAccount(ControllerCredentialStorage())
    await account.signIn(email: "guest@example.com", password: "correct horse battery")
    var sockets = connections.makeIterator()
    let controller = makeShareCodeController(account, codes: codes, clock: clock) { sockets.next() }
    controller.connect(to: accountServer)
    try await connections[0].waitForRegistration()
    try await connections[0].deliver(SignalingMessage(.deviceList([accountHost])))
    return (controller, account)
}

@MainActor private func sentCodes(_ connection: FakeSignalingConnection) -> [String] {
    connection.sent.compactMap { if case let .useShareCode(code) = $0.payload { code } else { nil } }
}

@Test(.timeLimit(.minutes(1))) @MainActor func aShareCodeNeedsASignedInController() async throws {
    let account = makeControllerAccount(ControllerCredentialStorage())
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let codes = MemoryShareCodeStore<SharedHostCodes>()
    let controller = makeShareCodeController(account, codes: codes) { connection }
    controller.addShareCode("7K3M-Q9TD-2XWB")
    #expect(controller.shareCodeNotice == "登录账号并连上 Go 服务后才能添加分享码。")
    #expect(codes.load() == nil)
    #expect(sentCodes(connection).isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aShareCodeIsSentKeptAndSentAgainAfterReconnecting() async throws {
    let codes = MemoryShareCodeStore<SharedHostCodes>()
    let clock = ReconnectClock()
    let first = FakeSignalingConnection()
    let second = FakeSignalingConnection()
    defer { second.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [first, second], clock: clock)

    controller.addShareCode("7k3m q9td 2xwb")
    try #require(await waitFor(loopbackHangLimit) { sentCodes(first) == ["7K3M-Q9TD-2XWB"] })
    #expect(controller.pendingShareCodes == ["7K3M-Q9TD-2XWB"])
    try await first.deliver(SignalingMessage(.shareCodeAccepted(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")))
    try await first.deliver(SignalingMessage(.deviceList([accountHost, sharedHost])))
    #expect(controller.hosts.contains(sharedHost))
    #expect(controller.pendingShareCodes.isEmpty)
    #expect(codes.load()?.entries == [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")])
    #expect(codes.load()?.accountID == "ACCOUNT")

    // The grant lasts only while connected: the next connection sends the code again.
    first.finish(throwing: CancellationError())
    try await Task.sleep(for: .milliseconds(50))
    clock.advance(to: 2)
    try await second.waitForRegistration()
    try await second.deliver(SignalingMessage(.deviceList([accountHost])))
    try #require(await waitFor(loopbackHangLimit) { sentCodes(second) == ["7K3M-Q9TD-2XWB"] })
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRejectedShareCodeIsForgottenAndExplained() async throws {
    let codes = MemoryShareCodeStore<SharedHostCodes>()
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [connection])
    controller.addShareCode("ABCD-EFGH-JKMN")
    try #require(await waitFor(loopbackHangLimit) { sentCodes(connection) == ["ABCD-EFGH-JKMN"] })
    try await connection.deliver(SignalingMessage(.shareCodeRejected(code: "ABCD-EFGH-JKMN", reason: "分享码无效或已更换")))
    #expect(controller.shareCodeNotice == "分享码无效或已更换")
    #expect(codes.load()?.entries == [])
    #expect(controller.pendingShareCodes.isEmpty)
    controller.addShareCode("7K3M-Q9TD")
    #expect(controller.shareCodeNotice == "分享码是 12 位字母和数字，例如 7K3M-Q9TD-2XWB。")
}

@Test(.timeLimit(.minutes(1))) @MainActor func aTemporaryShareCodeRejectionKeepsTheCode() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [connection])
    try #require(await waitFor(loopbackHangLimit) { sentCodes(connection) == ["7K3M-Q9TD-2XWB"] })
    // Sent again after a reconnect, the code may meet a refusal that has nothing to do with it (DKS-520).
    try await connection.deliver(SignalingMessage(.shareCodeRejected(
        code: "7K3M-Q9TD-2XWB", reason: "分享码输错次数太多，请 15 分钟后再试", temporary: true
    )))
    #expect(controller.shareCodeNotice == "分享码输错次数太多，请 15 分钟后再试")
    #expect(controller.pendingShareCodes.isEmpty)
    #expect(codes.load()?.entries == [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRejectedCredentialTakesTheShareCodesWithIt() async throws {
    // A password reset makes the Go service refuse the credential (4007). Signed in again, the controller does not send
    // the codes of the old sign-in (DKS-520).
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let clock = ReconnectClock()
    let first = FakeSignalingConnection()
    let second = FakeSignalingConnection()
    defer { second.finish() }
    let (controller, account) = try await connectedForShareCodes(codes, connections: [first, second], clock: clock)
    try #require(await waitFor(loopbackHangLimit) { sentCodes(first) == ["7K3M-Q9TD-2XWB"] })

    first.finish(throwing: .credentialRejected)
    try #require(await waitFor(loopbackHangLimit) { controller.serverStatus == .failed(.credentialRejected) })
    await account.signIn(email: "guest@example.com", password: "correct horse battery")
    #expect(account.credential?.credential == "CREDENTIAL-2")
    controller.connect(to: accountServer)
    clock.advance(to: 120)
    try await second.waitForRegistration()
    try await second.deliver(SignalingMessage(.deviceList([accountHost])))
    try await Task.sleep(for: .milliseconds(100))
    #expect(sentCodes(second).isEmpty)

    // A code added in the new sign-in is kept for it.
    controller.addShareCode("ABCD-EFGH-JKMN")
    try #require(await waitFor(loopbackHangLimit) { sentCodes(second) == ["ABCD-EFGH-JKMN"] })
    #expect(codes.load()?.entries == [.init(code: "ABCD-EFGH-JKMN")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRevokedSharedHostIsForgottenWithTheReason() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [connection])
    try await connection.deliver(SignalingMessage(.deviceList([accountHost, sharedHost])))
    try await connection.deliver(SignalingMessage(.shareCodeRevoked(hostInstallationID: "shared-1", reason: "主机已更换分享码")))
    #expect(controller.shareCodeNotice == "「Office Mac」已不再分享给你：主机已更换分享码")
    #expect(codes.load()?.entries == [])
}

@Test(.timeLimit(.minutes(1))) @MainActor func removingASharedHostTellsTheGoServiceAndForgetsTheCode() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, account) = try await connectedForShareCodes(codes, connections: [connection])
    try await connection.deliver(SignalingMessage(.deviceList([accountHost, sharedHost])))
    let credential = try #require(account.credential)
    controller.removeSharedHost(accountHost)
    #expect(codes.load()?.entries.count == 1, "only a shared host can be removed")
    controller.removeSharedHost(sharedHost)
    #expect(codes.load()?.entries == [])
    // Giving up a shared host is not signing out: the device credential stays (DKS-499).
    #expect(account.credential == credential)
    try #require(await waitFor(loopbackHangLimit) {
        connection.sent.contains(SignalingMessage(.removeSharedHost(hostInstallationID: "shared-1")))
    })
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutForgetsTheShareCodes() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [connection])
    await controller.signOut()
    #expect(codes.load() == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func codesKeptForAnotherAccountAreNotSent() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: StoredDeviceCredential(credential: "CREDENTIAL-1", accountID: "SOMEONE-ELSE", email: "other@example.com",
                                    serverAddress: accountServer),
        entries: [.init(code: "7K3M-Q9TD-2XWB")]
    ))
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    _ = try await connectedForShareCodes(codes, connections: [connection])
    try await Task.sleep(for: .milliseconds(100))
    #expect(sentCodes(connection).isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aShareCodeTheGoServiceDoesNotAnswerStopsWaiting() async throws {
    // The Go service never answers useShareCode, for example because the answer was lost.
    let clock = ReconnectClock()
    let codes = MemoryShareCodeStore<SharedHostCodes>()
    let connection = FakeSignalingConnection()
    defer { connection.finish() }
    let (controller, _) = try await connectedForShareCodes(codes, connections: [connection], clock: clock)
    controller.addShareCode("7K3M-Q9TD-2XWB")
    try #require(await waitFor(loopbackHangLimit) { sentCodes(connection) == ["7K3M-Q9TD-2XWB"] })
    clock.advance(to: 9)
    try await Task.sleep(for: .milliseconds(50))
    #expect(controller.pendingShareCodes == ["7K3M-Q9TD-2XWB"])
    clock.advance(to: 11)
    try #require(await waitFor(loopbackHangLimit) { controller.pendingShareCodes.isEmpty })
    #expect(controller.shareCodeNotice == "Go 服务没有回应分享码，请稍后再试。")
}

// MARK: - Sign-in first (DKS-509)

/// The signaling connections a controller opens, observable so a test waits for the next one without polling.
@MainActor @Observable private final class StartupSockets {
    private(set) var created: [FakeSignalingConnection] = []

    func make() -> FakeSignalingConnection {
        let socket = FakeSignalingConnection()
        created.append(socket)
        return socket
    }

    func finishAll() { created.forEach { $0.finish() } }
}

/// Waits until `ready` holds, woken by changes of the observable state it reads; false after `timeout`.
@MainActor private func eventually(
    _ timeout: Duration = loopbackHangLimit, _ ready: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while true {
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let satisfied = withObservationTracking { ready() } onChange: { change.yield() }
        if satisfied { return true }
        let timer = Task {
            try? await Task.sleep(until: deadline)
            change.finish()
        }
        var iterator = changes.makeAsyncIterator()
        let changed = await iterator.next() != nil
        timer.cancel()
        guard changed else { return ready() }
    }
}

@MainActor private func signedInKeychain() async -> ControllerCredentialStorage {
    let keychain = ControllerCredentialStorage()
    await makeControllerAccount(keychain).signIn(email: "owner@example.com", password: "correct horse battery")
    return keychain
}

@Test(.timeLimit(.minutes(1))) @MainActor func withoutACredentialTheControllerStartsAtSignInAndNeverShowsTheMainWindow() async throws {
    let account = makeControllerAccount(ControllerCredentialStorage())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    #expect(controller.startupPhase == .signIn)

    controller.connect(to: accountServer)
    #expect(controller.startupPhase == .signIn)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    // Even a host list for a registration without a credential does not open the main window.
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .signIn)
    sockets.created[0].finish(throwing: .accountRequired)
    try #require(await eventually { controller.serverStatus == .failed(.accountRequired) })
    #expect(controller.startupPhase == .signIn)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingInEntersTheMainWindowOnlyAfterRegisteringWithTheCredential() async throws {
    let account = makeControllerAccount(ControllerCredentialStorage())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    sockets.created[0].finish(throwing: .accountRequired)
    try #require(await eventually { controller.serverStatus == .failed(.accountRequired) })

    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(controller.startupPhase == .connecting)
    try #require(await eventually { sockets.created.count == 2 })
    try await sockets.created[1].waitForRegistration()
    #expect(sockets.created[1].sent.first?.deviceCredential == "CREDENTIAL-1")
    #expect(controller.startupPhase == .connecting)

    try await sockets.created[1].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .ready)
    #expect(controller.hosts == [accountHost])
}

@Test(.timeLimit(.minutes(1))) @MainActor func aStoredCredentialRegistersAndGoesStraightToTheMainWindow() async throws {
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    #expect(controller.startupPhase == .connecting)

    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    #expect(controller.startupPhase == .connecting)
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .ready)
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (NWError.posix(.ECONNREFUSED) as any Error, ServerConnectionFailure.network(.connectionRefused)),
    (SignalingCloseError(reason: "could not save device registration", code: .protocolCode(.internalServerError))
        as any Error, .network(.serviceError)),
    (SignalingExit.upgradeRequired(minimumAppVersion: "2.0") as any Error, .upgradeRequired(minimumAppVersion: "2.0")),
])
@MainActor func aStoredCredentialThatCannotRegisterStaysAtSignInWithTheReasonUntilARetryWorks(
    error: any Error, failure: ServerConnectionFailure
) async throws {
    let clock = ReconnectClock()
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account, clock: clock) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    sockets.created[0].finish(throwing: error)
    try #require(await eventually { controller.startupPhase == .failed(failure) })
    #expect(controller.hosts.isEmpty)
    #expect(account.credential != nil, "only a rejected credential is forgotten")

    controller.retryConnection()
    #expect(controller.startupPhase == .connecting)
    try #require(await eventually { sockets.created.count == 2 })
    try await sockets.created[1].waitForRegistration()
    try await sockets.created[1].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .ready)
}

@Test(.timeLimit(.minutes(1))) @MainActor func automaticRetriesKeepTheReasonOnScreenInsteadOfFlickering() async throws {
    let clock = ReconnectClock()
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account, clock: clock) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    sockets.created[0].finish(throwing: NWError.posix(.ECONNREFUSED))
    try #require(await eventually { controller.startupPhase == .failed(.network(.connectionRefused)) })

    // The controller still tries again by itself every 8 seconds; the window keeps the last reason meanwhile.
    clock.advance(to: 8)
    try #require(await eventually { sockets.created.count == 2 })
    try await sockets.created[1].waitForRegistration()
    #expect(controller.serverStatus == .reconnecting)
    #expect(controller.startupPhase == .failed(.network(.connectionRefused)))
    sockets.created[1].finish(throwing: NWError.posix(.ETIMEDOUT))
    try #require(await eventually { controller.startupPhase == .failed(.network(.timeout)) })

    // Retrying again while it is connecting does not open a second connection.
    controller.retryConnection()
    controller.retryConnection()
    try #require(await eventually { sockets.created.count == 3 })
    try await sockets.created[2].waitForRegistration()
    try await sockets.created[2].deliver(SignalingMessage(.deviceList([])))
    #expect(controller.startupPhase == .ready)
    // The automatic retry that was due at 16 seconds was replaced: it never opens a fourth connection.
    clock.advance(to: 16)
    #expect(await !eventually(.seconds(1)) { sockets.created.count > 3 })
    #expect(controller.serverStatus == .connected("desktop.example"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRejectedCredentialAtStartupReturnsToEmailAndPassword() async throws {
    let keychain = await signedInKeychain()
    let account = makeControllerAccount(keychain)
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    sockets.created[0].finish(throwing: .credentialRejected)
    try #require(await eventually { controller.startupPhase == .signIn })
    #expect(keychain.credential == nil)
    guard case .signedOut(reason: .some) = account.state else {
        Issue.record("the sign-in should say the sign-in expired: \(account.state)")
        return
    }

    // Signing in again waits for the new registration before the main window.
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(controller.startupPhase == .connecting)
    try #require(await eventually { sockets.created.count == 2 })
    try await sockets.created[1].waitForRegistration()
    try await sockets.created[1].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .ready)
}

@Test(.timeLimit(.minutes(1))) @MainActor func losingTheNetworkInTheMainWindowKeepsItUntilTheCredentialIsRejected() async throws {
    let clock = ReconnectClock()
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account, clock: clock) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    try #require(controller.startupPhase == .ready)

    sockets.created[0].finish(throwing: NWError.posix(.ETIMEDOUT))
    try #require(await eventually { controller.serverStatus == .reconnecting && sockets.created.count == 1 })
    #expect(controller.startupPhase == .ready)
    clock.advance(to: 1)
    try #require(await eventually { sockets.created.count == 2 })
    sockets.created[1].finish(throwing: NWError.posix(.ECONNREFUSED))
    try #require(await eventually { controller.serverStatus == .failed(.network(.connectionRefused)) })
    #expect(controller.startupPhase == .ready)
    #expect(controller.startupPhase.window == .main)
    // 「重试」 belongs to the sign-in window: in the main window it changes nothing.
    controller.retryConnection()
    #expect(controller.serverStatus == .failed(.network(.connectionRefused)))

    clock.advance(to: 9)
    try #require(await eventually { sockets.created.count == 3 })
    sockets.created[2].finish(throwing: .credentialRejected)
    try #require(await eventually { controller.startupPhase == .signIn })
    #expect(controller.startupPhase.window == .signIn)
}

@Test(arguments: [
    (ControllerStartupPhase.signIn, ControllerWindow.signIn), (.connecting, .signIn),
    (.failed(.network(.timeout)), .signIn), (.failed(.upgradeRequired(minimumAppVersion: nil)), .signIn), (.ready, .main),
])
func onlyARegisteredControllerShowsTheMainWindow(phase: ControllerStartupPhase, window: ControllerWindow) {
    #expect(phase.window == window)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutOfAFailedRegistrationAsksForAnotherAccount() async throws {
    let keychain = await signedInKeychain()
    let account = makeControllerAccount(keychain)
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    sockets.created[0].finish(throwing: .upgradeRequired(minimumAppVersion: "2.0"))
    try #require(await eventually { controller.startupPhase == .failed(.upgradeRequired(minimumAppVersion: "2.0")) })

    await controller.signOut()
    #expect(controller.startupPhase == .signIn)
    #expect(keychain.credential == nil)
    #expect(account.state == .signedOut(reason: nil))
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutReturnsToSignInAndTheNextSignInConnectsFirst() async throws {
    let keychain = ControllerCredentialStorage()
    let clock = ReconnectClock()
    let (controller, account, connection, _) = try await signedInSession(keychain, clock: clock, peer: AnswerPeer())
    defer { connection.finish() }
    try #require(controller.startupPhase == .ready)

    await controller.signOut()
    #expect(controller.startupPhase == .signIn)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(controller.startupPhase == .connecting)
}

@Test(.timeLimit(.minutes(1))) @MainActor func changingTheGoServiceAddressAsksForASignInThere() async throws {
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    try #require(controller.startupPhase == .ready)

    controller.connect(to: "https://other.example:9443")
    #expect(controller.startupPhase == .signIn)
    try #require(await eventually { sockets.created.count == 2 })
    try await sockets.created[1].waitForRegistration()
    // Back on the credential's own Go service, it registers again before the main window.
    controller.connect(to: accountServer)
    #expect(controller.startupPhase == .connecting)
    try #require(await eventually { sockets.created.count == 3 })
    try await sockets.created[2].waitForRegistration()
    try await sockets.created[2].deliver(SignalingMessage(.deviceList([accountHost])))
    #expect(controller.startupPhase == .ready)
}

/// DKS-543: under 「连不上 Go 服务」 the explanation does not say it again: what to check, and that it keeps trying.
@Test(arguments: [
    (ServerConnectionFailure.network(.timeout), "请检查本机网络（连接超时）。控制端会自动重试。"),
    (.network(.connectionRefused), "请检查本机网络（Go 服务拒绝连接）。控制端会自动重试。"),
    (.network(.addressResolution), "请检查本机网络（地址解析失败）。控制端会自动重试。"),
    (.network(.interrupted), "请检查本机网络（网络连接已中断）。控制端会自动重试。"),
    (.upgradeRequired(minimumAppVersion: "2.0"), "控制端版本过低，请升级到 2.0 或更高版本"),
    (.upgradeRequired(minimumAppVersion: nil), "控制端版本过低，请升级到最新版本"),
    (.network(.certificate), "证书验证失败"),
    (.network(.tlsHandshake), "TLS 握手失败"),
    // The Go service closed the connection with 1008 or 1011: not this Mac's network (DKS-577).
    (.network(.signalingRefused), "Go 服务拒绝信令，请联系管理员确认 Go 服务和 App 都是最新版本"),
    (.network(.serviceError), "Go 服务内部错误，请稍后重试；一直这样时请联系管理员"),
])
func theSignInWindowExplainsWhyTheControllerCannotRegister(failure: ServerConnectionFailure, shown: String) {
    #expect(failure.startupExplanation == shown)
    if failure.startupTitle == "连不上 Go 服务" { #expect(!shown.contains("连不上")) }
}

@Test(arguments: [
    (ServerConnectionFailure.network(.timeout), "连不上 Go 服务"), (.network(.connectionRefused), "连不上 Go 服务"),
    (.network(.addressResolution), "连不上 Go 服务"), (.network(.interrupted), "连不上 Go 服务"),
    (.network(.tlsHandshake), "连不上 Go 服务"), (.network(.other), "连不上 Go 服务"), (.invalidAddress, "连不上 Go 服务"),
    (.upgradeRequired(minimumAppVersion: "2.0"), "需要更新控制端"), (.replaced, "Go 服务拒绝了登录"),
    (.network(.certificate), "Go 服务拒绝了登录"),
    // The Go service refused the signaling message (1008), or failed itself (1011): see DKS-577.
    (.network(.signalingRefused), "Go 服务拒绝了登录"), (.network(.serviceError), "连不上 Go 服务"),
])
func theSignInWindowTellsAnUnreachableGoServiceFromARefusal(failure: ServerConnectionFailure, title: String) {
    #expect(failure.startupTitle == title)
}

/// A relayed session whose video arrives steadily: every read is one second after the last, so the overlay's rates stay
/// the same however often the real 1-second sampling also reads.
@MainActor private func steadyRelayedSession() -> () async -> PeerStatistics {
    var second = 0.0
    return {
        second += 1
        return PeerStatistics(
            inboundVideo: .init(
                id: "video", timestampSeconds: second, framesPerSecond: 59.8, framesDecoded: second * 60,
                bytesReceived: second * 1_026_250, packetsReceived: second * 996, packetsLost: second * 4,
                frameWidth: 2560, frameHeight: 1440
            ),
            selectedCandidatePair: .init(localType: .relay, remoteType: .serverReflexive, roundTripTimeSeconds: 0.0185)
        )
    }
}

@MainActor private func sessionStatsSent(_ connection: FakeSignalingConnection) -> [SessionStats] {
    connection.sent.compactMap {
        if case let .sessionStats(stats) = $0.payload { stats } else { nil }
    }
}

private func steadyRelayedReport(_ sessionID: String) -> SessionStats {
    SessionStats(
        sessionID: sessionID, path: .relay, localCandidateType: .relay, remoteCandidateType: .serverReflexive,
        rttMs: 18.5, bitrateKbps: 8_210, fps: 59.8, packetLossPercent: 0.4, width: 2560, height: 1440
    )
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionReportsTheOverlaysNumbersEveryTenSecondsUntilItEnds() async throws {
    let clock = ReconnectClock()
    let fixture = try await ControllerFixture(now: { clock.now }, sleepUntil: clock.sleep)
    defer { fixture.connection.finish() }
    fixture.peer.onReadStatistics = steadyRelayedSession()
    try await fixture.startSession(openInput: true)
    _ = await fixture.controller.sampleStatistics()
    _ = await fixture.controller.sampleStatistics()

    clock.advance(to: 9)
    await Task.yield()
    #expect(sessionStatsSent(fixture.connection).isEmpty)
    clock.advance(to: 10)
    try #require(await waitFor(loopbackHangLimit) { sessionStatsSent(fixture.connection).count == 1 })
    #expect(sessionStatsSent(fixture.connection) == [steadyRelayedReport("session-1")])
    clock.advance(to: 20)
    try #require(await waitFor(loopbackHangLimit) { sessionStatsSent(fixture.connection).count == 2 })
    #expect(sessionStatsSent(fixture.connection).last == steadyRelayedReport("session-1"))

    await fixture.controller.disconnect()
    clock.advance(to: 30)
    clock.advance(to: 40)
    for _ in 0..<20 { await Task.yield() }
    #expect(sessionStatsSent(fixture.connection).count == 2)
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionKeepsReportingItsQualityAfterItReconnects() async throws {
    let clock = ReconnectClock()
    let connection = FakeSignalingConnection()
    let original = AnswerPeer()
    let replacement = AnswerPeer()
    var peers = [original, replacement]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peers.removeFirst() },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in connection }, keyboard: FakeKeyboardTap(),
        now: { clock.now }, sleepUntil: clock.sleep
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    try await connection.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    original.onReadStatistics = steadyRelayedSession()
    controller.setSessionPictureReady(true)
    original.onInput?(.opened)
    _ = await controller.sampleStatistics()
    _ = await controller.sampleStatistics()
    clock.advance(to: 10)
    try #require(await waitFor(loopbackHangLimit) { sessionStatsSent(connection).count == 1 })

    // The path fails and the controller reconnects a second later with a new session, which reports 10 seconds
    // after it started; nothing is reported for the old one in between.
    await original.onPathChange?(.failed)
    #expect(controller.state == .reconnecting)
    clock.advance(to: 11)
    try #require(await waitFor(loopbackHangLimit) { connection.requestedHosts.count == 2 })
    try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    replacement.onReadStatistics = steadyRelayedSession()
    await replacement.onPathChange?(.relay)
    controller.setSessionPictureReady(true)
    replacement.onInput?(.opened)
    #expect(controller.state == .relay)
    _ = await controller.sampleStatistics()
    _ = await controller.sampleStatistics()

    clock.advance(to: 20)
    for _ in 0..<20 { await Task.yield() }
    #expect(sessionStatsSent(connection).count == 1)
    clock.advance(to: 21)
    try #require(await waitFor(loopbackHangLimit) { sessionStatsSent(connection).count == 2 })
    #expect(sessionStatsSent(connection).last == steadyRelayedReport("session-2"))
}

@Test func sessionStatsLeaveOutWhatTheOverlayDoesNotKnow() throws {
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
        SignalingMessage(.sessionStats(SessionStats(sessionID: "session-1", path: .direct, rttMs: 3)))
    )) as? [String: Any]
    #expect(json?.keys.sorted() == ["path", "rttMs", "sessionId", "type"])
}

// MARK: - Screen thumbnails on the host cards (DKS-515)

@Test(.timeLimit(.minutes(1))) @MainActor func hostCardShowsTheThumbnailAPlaceholderOrThatTheHostIsOffline() async throws {
    let connection = FakeSignalingConnection()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        makeConnection: { _ in connection }
    )
    defer { connection.finish() }
    controller.connect(to: "server")
    try await connection.waitForRegistration()
    func mini(online: Bool = true, status: [HostStatus] = []) -> Device {
        Device(role: .host, name: "mac mini", installationID: "mini-1", online: online, status: status)
    }
    func preview() throws -> HostCardPreview { controller.hostPreview(for: try #require(controller.hosts.first)) }
    func thumbnail(_ picture: UInt8) -> HostThumbnail {
        HostThumbnail(jpeg: Data([0xFF, 0xD8, 0xFF, picture]), capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
                      width: 320, height: 200)
    }
    func deliver(_ notices: HostThumbnailNotice...) async throws {
        try await connection.deliver(SignalingMessage(.hostThumbnails(notices)))
    }

    // No picture yet: the first letter of the host's name.
    try await connection.deliver(SignalingMessage(.deviceList([mini()])))
    #expect(try preview() == .placeholder(initial: "M"))

    // A picture for a host the list does not hold is no use.
    try await deliver(HostThumbnailNotice(hostInstallationID: "mini-1", update: .image(thumbnail(1))),
                      HostThumbnailNotice(hostInstallationID: "elsewhere", update: .image(thumbnail(2))))
    #expect(try preview() == .thumbnail(thumbnail(1)))
    #expect(controller.hostPreview(for: Device(role: .host, name: "iMac", installationID: "elsewhere", online: true))
        == .placeholder(initial: "I"))

    // A locked host shows the lock, not the screen from before.
    try await connection.deliver(SignalingMessage(.deviceList([mini(status: [.screenLocked])])))
    #expect(try preview() == .screenLocked)
    try await connection.deliver(SignalingMessage(.deviceList([mini()])))
    #expect(try preview() == .thumbnail(thumbnail(1)))

    // Turned off on the host.
    try await deliver(HostThumbnailNotice(hostInstallationID: "mini-1", update: .cleared))
    #expect(try preview() == .placeholder(initial: "M"))

    // Offline: the placeholder, dimmed. Back online, the old picture is gone until the host sends a new one.
    try await deliver(HostThumbnailNotice(hostInstallationID: "mini-1", update: .image(thumbnail(3))))
    #expect(try preview() == .thumbnail(thumbnail(3)))
    try await connection.deliver(SignalingMessage(.deviceList([mini(online: false)])))
    #expect(try preview() == .offline(initial: "M"))
    try await deliver(HostThumbnailNotice(hostInstallationID: "mini-1", update: .image(thumbnail(4))))
    #expect(try preview() == .offline(initial: "M"))
    try await connection.deliver(SignalingMessage(.deviceList([mini()])))
    #expect(try preview() == .placeholder(initial: "M"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutForgetsTheHostThumbnails() async throws {
    let (controller, _, connection, _) = try await signedInSession(
        ControllerCredentialStorage(), clock: ReconnectClock(), peer: AnswerPeer()
    )
    defer { connection.finish() }
    let picture = HostThumbnail(jpeg: Data([0xFF, 0xD8, 0xFF, 1]), capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                width: 320, height: 200)
    try await connection.deliver(SignalingMessage(.hostThumbnails([
        HostThumbnailNotice(hostInstallationID: accountHost.installationID, update: .image(picture)),
    ])))
    #expect(controller.hostPreview(for: accountHost) == .thumbnail(picture))

    await controller.signOut()
    #expect(controller.hostPreview(for: accountHost) == .placeholder(initial: "M"))
}

// MARK: - Errors, disconnections and empty states say what to do next (DKS-543)

/// B1: an ended session offers 「重新连接」 as the default and 「关闭窗口」; the same window asks the same host again.
/// A host without the permissions offers only 「关闭窗口」 and says where to grant them.
@Test(.timeLimit(.minutes(1))) @MainActor func endedSessionOffersToReconnectToTheSameHost() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    #expect(fixture.controller.sessionEndScreen == nil)
    try await fixture.startSession(openInput: true)
    #expect(fixture.controller.sessionEndScreen == nil)

    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    let ended = try #require(fixture.controller.sessionEndScreen)
    #expect(ended.title == "Mac mini 上有人断开了会话")
    #expect(ended.detail == nil)
    #expect(ended.reconnect == .available)
    #expect(ended.defaultAction == .reconnect)

    let requests = fixture.connection.requestedHosts.count
    #expect(try await fixture.controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts.count == requests + 1)
    #expect(fixture.connection.requestedHosts.last == fixture.host.installationID)
    #expect(fixture.controller.state == .connecting)
    #expect(fixture.controller.sessionEndScreen == nil)

    try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostPermissionsMissing)))
    let refused = try #require(fixture.controller.sessionEndScreen)
    #expect(refused.title == "无法开始会话")
    #expect(refused.detail?.contains("请在 Mac mini 上打开主机窗口授权") == true)
    #expect(refused.reconnect == nil)
    #expect(refused.defaultAction == .closeWindow)
    #expect(try await !fixture.controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts.count == requests + 1)
}

/// DKS-601: 「重新连接」 asks the host the ended session was with, not another online host: here the second of two
/// online hosts, while the first comes first in the list.
@Test(.timeLimit(.minutes(1))) @MainActor func reconnectingAnEndedSessionAsksItsOwnHostAmongOthers() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let first = Device(role: .host, name: "客厅的 Mac mini", installationID: "mini-0", online: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([first, fixture.host])))
    try #require(fixture.controller.hosts.map(\.installationID) == ["mini-0", "mini-1"])
    try await fixture.startSession(openInput: true)
    try #require(fixture.connection.requestedHosts == ["mini-1"])

    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    try #require(fixture.controller.sessionEndScreen?.reconnect == .available)
    #expect(try await fixture.controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts == ["mini-1", "mini-1"])
    #expect(fixture.controller.sessionHostID == "mini-1")
    #expect(fixture.controller.sessionWindowHostName == "Mac mini")
}

/// B1: 「重新连接」 stays disabled, saying why, while the host is offline or the Go service out of reach.
@Test(.timeLimit(.minutes(1))) @MainActor func reconnectingAnEndedSessionWaitsForTheHostAndTheGoService() async throws {
    let fixture = try await ControllerFixture(sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
    defer { fixture.connection.finish() }
    try await fixture.startSession(openInput: true)
    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    let offline = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([offline])))
    #expect(fixture.controller.sessionEndScreen?.reconnect == .unavailable)
    #expect(fixture.controller.sessionEndScreen?.detail == "Mac mini 重新上线后才能重新连接。")
    #expect(fixture.controller.sessionEndScreen?.defaultAction == .closeWindow)
    let requests = fixture.connection.requestedHosts.count
    #expect(try await !fixture.controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts.count == requests)

    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    #expect(fixture.controller.sessionEndScreen?.reconnect == .available)

    fixture.connection.finish()
    try #require(await eventually { fixture.controller.listedHostsAreStale })
    #expect(fixture.controller.sessionEndScreen?.reconnect == .unavailable)
    #expect(fixture.controller.sessionEndScreen?.detail == "连上 Go 服务后才能重新连接。")
    #expect(try await !fixture.controller.reconnectEndedSession())
}

private enum HostUpdateEnd: CaseIterable {
    /// The owner chose to install now during a session: the host says why over the input channel.
    case overTheInputChannel
    /// The host refuses a session while it installs, before the input channel opens.
    case refusedOverSignaling
}

/// DKS-595: a host that ends the session to install an update says so with `hostUpdating`, and the controller shows it
/// as it comes, whatever the device list says. The window says when 「重新连接」 can work again.
@Test(.timeLimit(.minutes(1)), arguments: HostUpdateEnd.allCases)
@MainActor private func hostEndingTheSessionForAnUpdateSaysItIsInstalling(end: HostUpdateEnd) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    switch end {
    case .overTheInputChannel:
        try await fixture.startSession(openInput: true)
        await fixture.peer.onPathChange?(.direct)
        fixture.peer.onInput?(.sessionEnded(.hostUpdating))
        // The host reports the end to the Go service itself; the controller says it heard it.
        let reported = SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .peerEnded))
        try #require(await waitFor(loopbackHangLimit) { fixture.connection.sent.contains(reported) })
    case .refusedOverSignaling:
        try await fixture.startSession()
        try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1",
                                                                            reason: .hostUpdating)))
    }
    #expect(fixture.controller.state == .disconnected(.hostUpdating))
    #expect(fixture.controller.reconnectStartedAt == nil)
    #expect(fixture.controller.stateLabel == "Mac mini 正在安装更新，会话已结束")
    let screen = try #require(fixture.controller.sessionEndScreen)
    #expect(screen.title == "Mac mini 正在安装更新，会话已结束")

    // Installing, the host goes offline.
    let installing = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([installing])))
    #expect(fixture.controller.stateLabel == "Mac mini 正在安装更新，会话已结束")
    #expect(fixture.controller.sessionEndScreen?.reconnect == .unavailable)
    #expect(fixture.controller.sessionEndScreen?.detail == "主机装好更新后会自动重新上线，之后可以重新连接。")

    // Back with the new version: the next session that someone on the Mac mini ends reads as before.
    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    #expect(fixture.controller.sessionEndScreen?.reconnect == .available)
    #expect(try await fixture.controller.reconnectEndedSession())
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    fixture.peer.onInput?(.opened)
    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    #expect(fixture.controller.stateLabel == "Mac mini 上有人断开了会话")
}

/// DKS-595 removed the guess of DKS-543: an `updating` report right after someone on the Mac mini ended the session
/// no longer makes the controller say the host is installing an update. Only `hostUpdating` says so.
@Test(.timeLimit(.minutes(1))) @MainActor func anUpdatingReportDoesNotRewriteWhoEndedTheSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let updating = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true, status: [.updating])
    try await fixture.startSession(openInput: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([updating])))
    fixture.peer.onInput?(.sessionEnded(.peerEnded))
    try await fixture.connection.deliver(SignalingMessage(.deviceList([updating])))
    #expect(fixture.controller.state == .disconnected(.hostEndedSession))
    #expect(fixture.controller.stateLabel == "Mac mini 上有人断开了会话")
    #expect(fixture.controller.sessionEndScreen?.title == "Mac mini 上有人断开了会话")
    // The update still blocks 「重新连接」 while it lasts.
    #expect(fixture.controller.sessionEndScreen?.reconnect == .unavailable)
    #expect(fixture.controller.sessionEndScreen?.detail == "主机装好更新后会自动重新上线，之后可以重新连接。")
}

private enum OtherSessionEndTiming: CaseIterable { case inSession, reconnecting }

/// DKS-601: a `sessionEnded` whose session id is not this session's, `hostUpdating` included, leaves this session
/// alone, in a session as while it reconnects. The Go service relays only the ends of the session itself (DKS-595);
/// the controller checks the id too. This session's own end still ends it.
@Test(.timeLimit(.minutes(1)), arguments: OtherSessionEndTiming.allCases,
      [DisconnectReason.hostUpdating, .hostDisconnected, .hostEndedSession, .peerEnded, .networkInterrupted,
       .networkPathChanged])
@MainActor private func anEndOfAnotherSessionLeavesThisOneAlone(
    timing: OtherSessionEndTiming, reason: DisconnectReason
) async throws {
    let fixture = try await ControllerFixture(sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) })
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    try await fixture.startSession(openInput: true)
    await fixture.peer.onPathChange?(.direct)
    controller.setSessionPictureReady(true)
    if timing == .reconnecting { await fixture.peer.onPathChange?(.failed) }
    let before = controller.state
    try #require(before == (timing == .inSession ? .direct : .reconnecting))
    let reconnectStartedAt = controller.reconnectStartedAt
    let sentBefore = fixture.connection.sent

    for other in ["session-0", "session-2", "another-host-session"] {
        try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: other, reason: reason)))
    }

    #expect(controller.state == before)
    #expect(controller.reconnectStartedAt == reconnectStartedAt)
    #expect(controller.sessionHostID == fixture.host.installationID)
    #expect(controller.sessionEndScreen == nil)
    #expect(controller.stateLabel == before.label)
    if timing == .inSession { #expect(!fixture.peer.closed) }
    #expect(!fixture.connection.sent.dropFirst(sentBefore.count).contains { $0.kind == .sessionEnded })

    guard timing == .inSession, !reason.isInterruption else { return }
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason)))
    #expect(controller.state == .disconnected(reason))
    #expect(fixture.peer.closed)
}

/// DKS-601: the controller is `.idle` after a request only when a restored session ends because the host went
/// offline before its window opened, so the host list says nothing about a session nobody saw. These are all the
/// ways there: the host refuses the restore as offline, ends it as offline, or the restore is interrupted and the
/// next host list has the host offline.
private enum RestoreLeftIdle: CaseIterable {
    case refusedAsOffline, endedAsOffline, interruptedOverSignaling, peerFailed
}

/// DKS-601: should the session window be open in `.idle`, it offers 「关闭窗口」 and 「重新连接」 like any ended
/// session, not a line of text: 「重新连接」 stays disabled while the host is offline and asks the same host again
/// once it is back. Before the first request there is no session window and no end screen.
@Test(.timeLimit(.minutes(1)), arguments: RestoreLeftIdle.allCases)
@MainActor private func aRestoreLeftIdleStillOffersToCloseTheWindowAndReconnect(path: RestoreLeftIdle) async throws {
    let fixture = try await ControllerFixture(resumeHostID: "mini-1")
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    let offline = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: false)
    try #require(controller.state == .connecting)
    #expect(controller.sessionEndScreen == nil)
    switch path {
    case .refusedAsOffline:
        try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostDisconnected)))
    case .endedAsOffline:
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
        try #require(controller.hasRestoredSessionWindowRequest)
        try await fixture.connection.deliver(SignalingMessage(
            .sessionEnded(sessionID: "restored", reason: .hostDisconnected)
        ))
    case .interruptedOverSignaling:
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
        try await fixture.connection.deliver(SignalingMessage(
            .sessionEnded(sessionID: "restored", reason: .networkInterrupted)
        ))
        try #require(controller.state == .disconnected(.networkInterrupted))
        try await fixture.connection.deliver(SignalingMessage(.deviceList([offline])))
    case .peerFailed:
        try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "restored", iceServers: [])))
        await fixture.peer.onPathChange?(.failed)
        try #require(controller.state == .disconnected(.networkInterrupted))
        try await fixture.connection.deliver(SignalingMessage(.deviceList([offline])))
    }
    if path != .interruptedOverSignaling && path != .peerFailed {
        try await fixture.connection.deliver(SignalingMessage(.deviceList([offline])))
    }
    try #require(controller.state == .idle)
    #expect(!controller.hasRestoredSessionWindowRequest)

    let screen = try #require(controller.sessionEndScreen)
    #expect(screen.title == "已断开（Mac mini 已离线，可能已休眠或断网）")
    #expect(screen.detail == "Mac mini 重新上线后才能重新连接。")
    #expect(screen.reconnect == .unavailable)
    #expect(screen.defaultAction == .closeWindow)
    let requests = fixture.connection.requestedHosts.count
    #expect(try await !controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts.count == requests)

    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    #expect(controller.sessionEndScreen?.reconnect == .available)
    #expect(controller.sessionEndScreen?.defaultAction == .reconnect)
    #expect(try await controller.reconnectEndedSession())
    #expect(fixture.connection.requestedHosts == Array(repeating: "mini-1", count: requests + 1))
    #expect(controller.state == .connecting)
    #expect(controller.sessionEndScreen == nil)
}

/// B2: losing the Go service keeps the last host list, greyed out with 「连接」 waiting, instead of 「暂无主机」.
/// Only a list the Go service sent says there are none; the next list replaces the kept one.
@Test(.timeLimit(.minutes(1))) @MainActor func lostGoServiceKeepsTheLastHostList() async throws {
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let clock = ReconnectClock()
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in AnswerPeer() },
        access: FakeControllerPermissionAccess(), makeConnection: { _ in sockets.make() }, keyboard: FakeKeyboardTap(),
        now: { clock.now }, sleepUntil: clock.sleep
    )
    let other = Device(role: .host, name: "Office Mac", installationID: "mini-2", online: true, status: [.localUserActive])
    #expect(controller.hostListEmptyState == .waitingForGoService)
    controller.connect(to: "server")
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost, other])))
    #expect(controller.listedHosts == [accountHost, other])
    #expect(!controller.listedHostsAreStale)
    #expect(controller.hostListEmptyState == nil)
    #expect(controller.hostCardStatus(for: other).map(\.label) == ["有人在用"])

    sockets.created[0].finish()
    try #require(await eventually { controller.listedHostsAreStale })
    #expect(controller.hosts.isEmpty)
    #expect(controller.listedHosts == [accountHost, other])
    #expect(controller.hostListEmptyState == nil)
    // What the host reported before the connection was lost may no longer hold.
    #expect(controller.hostCardStatus(for: other).isEmpty)
    #expect(controller.serverStatus.mainWindowRow == (.connecting, "正在重新连接 Go 服务…"))
    #expect(try await !controller.requestSession(with: accountHost))

    // The next attempt fails too: still the list, and still trying.
    clock.advance(to: 1)
    try #require(await eventually { sockets.created.count == 2 })
    sockets.created[1].finish(throwing: NWError.posix(.ETIMEDOUT))
    try #require(await eventually { controller.serverStatus == .failed(.network(.timeout)) })
    #expect(controller.listedHosts == [accountHost, other])
    #expect(controller.serverStatus.mainWindowRow == (.connecting, "正在重新连接 Go 服务…（上次：连接超时）"))

    // Back: the Go service's list, here an empty one, replaces the kept list.
    clock.advance(to: 9)
    try #require(await eventually { sockets.created.count == 3 })
    try await sockets.created[2].waitForRegistration()
    try await sockets.created[2].deliver(SignalingMessage(.deviceList([])))
    #expect(!controller.listedHostsAreStale)
    #expect(controller.listedHosts.isEmpty)
    #expect(controller.hostListEmptyState == .noHosts)
}

/// B2: the kept list belongs to the sign-in and the Go service: signing out or another address forgets it.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func signingOutOrAnotherGoServiceForgetsTheKeptHostList(changesAddress: Bool) async throws {
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    sockets.created[0].finish()
    try #require(await eventually { controller.listedHostsAreStale })

    if changesAddress {
        controller.connect(to: "https://other.example:9443")
    } else {
        await controller.signOut()
    }
    #expect(controller.listedHosts.isEmpty)
    #expect(!controller.listedHostsAreStale)
    #expect(controller.hostListEmptyState == .waitingForGoService)
}

/// B2: a registration the Go service refuses for good after the connection was lost (a rejected credential, a
/// removed device, no account) forgets the kept list too: this installation may no longer see those hosts.
@Test(.timeLimit(.minutes(1)), arguments: [SignalingExit.credentialRejected, .deviceRemoved, .accountRequired])
@MainActor func aRefusedRegistrationForgetsTheKeptHostList(refusal: SignalingExit) async throws {
    let account = makeControllerAccount(await signedInKeychain())
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let clock = ReconnectClock()
    let controller = makeAccountController(account, clock: clock) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    sockets.created[0].finish()
    try #require(await eventually { controller.listedHostsAreStale })

    clock.advance(to: 1)
    try #require(await eventually { sockets.created.count == 2 })
    sockets.created[1].finish(throwing: refusal)
    try #require(await eventually { if case .failed = controller.serverStatus { true } else { false } })
    #expect(controller.listedHosts.isEmpty)
    #expect(!controller.listedHostsAreStale)
    #expect(controller.hostListEmptyState == .waitingForGoService)
}

/// B2: signing in with another account shows none of the previous account's kept hosts, not even before the new
/// account's list arrives.
@Test(.timeLimit(.minutes(1))) @MainActor func anotherAccountDoesNotSeeTheKeptHostsOfThePreviousOne() async throws {
    let service = ControllerAccountService()
    let account = makeControllerAccount(ControllerCredentialStorage(), service: service)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let sockets = StartupSockets()
    defer { sockets.finishAll() }
    let controller = makeAccountController(account) { sockets.make() }
    controller.connect(to: accountServer)
    try #require(await eventually { sockets.created.count == 1 })
    try await sockets.created[0].waitForRegistration()
    try await sockets.created[0].deliver(SignalingMessage(.deviceList([accountHost])))
    sockets.created[0].finish()
    try #require(await eventually { controller.listedHostsAreStale })

    await account.signIn(email: "other@example.com", password: "another battery")
    #expect(account.credential?.credential == "CREDENTIAL-2")
    try #require(await eventually { sockets.created.count == 2 })
    #expect(controller.listedHosts.isEmpty)
    #expect(controller.hostListEmptyState == .waitingForGoService)

    let theirs = Device(role: .host, name: "Their Mac mini", installationID: "mini-9", online: true)
    try await sockets.created[1].waitForRegistration()
    try await sockets.created[1].deliver(SignalingMessage(.deviceList([theirs])))
    #expect(controller.listedHosts == [theirs])
}

/// B2: 「移除」 on a shared host's card kept from a lost connection waits like 「连接」. Removing it then would forget the
/// code while the card stayed until the Go service sent its list again.
@Test(.timeLimit(.minutes(1))) @MainActor func removingASharedHostWaitsForTheGoService() async throws {
    let codes = MemoryShareCodeStore(SharedHostCodes(
        for: firstShareCodeSignIn, entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "shared-1")]
    ))
    let first = FakeSignalingConnection()
    let second = FakeSignalingConnection()
    defer {
        first.finish()
        second.finish()
    }
    let clock = ReconnectClock()
    let (controller, _) = try await connectedForShareCodes(codes, connections: [first, second], clock: clock)
    try await first.deliver(SignalingMessage(.deviceList([accountHost, sharedHost])))
    #expect(controller.canRemoveSharedHost(sharedHost))
    #expect(!controller.canRemoveSharedHost(accountHost))

    first.finish()
    try #require(await eventually { controller.listedHostsAreStale })
    #expect(controller.listedHosts.contains(sharedHost))
    #expect(!controller.canRemoveSharedHost(sharedHost))
    // The connection went while the user confirmed: nothing is removed, and the window says why.
    #expect(controller.shareCodeNotice == nil)
    controller.removeSharedHost(sharedHost)
    #expect(codes.load()?.entries.map(\.code) == ["7K3M-Q9TD-2XWB"])
    #expect(controller.shareCodeNotice == "连上 Go 服务后才能移除别人分享的主机。")
    controller.dismissShareCodeNotice()
    controller.removeSharedHost(accountHost)
    #expect(controller.shareCodeNotice == nil, "not a shared host: nothing to say")

    clock.advance(to: 1)
    try await second.waitForRegistration()
    try await second.deliver(SignalingMessage(.deviceList([accountHost, sharedHost])))
    #expect(controller.canRemoveSharedHost(sharedHost))
}

/// B2, B4: the main window's top row says the controller keeps trying, with the last failure; it names a refusal
/// that waits for the user, and the outdated App first.
@Test(arguments: [
    (ServerConnectionStatus.connected("desktop.example"), ServerConnectionStatus.Tone.connected,
     "已连接 Go 服务（desktop.example）"),
    (.reconnecting, .connecting, "正在重新连接 Go 服务…"),
    (.failed(.network(.connectionRefused)), .connecting, "正在重新连接 Go 服务…（上次：Go 服务拒绝连接）"),
    (.failed(.network(.certificate)), .connecting, "正在重新连接 Go 服务…（上次：证书验证失败）"),
    (.failed(.replaced), .failed, "连不上 Go 服务：控制端已在另一处连接"),
    (.failed(.upgradeRequired(minimumAppVersion: "2.0")), .failed, "需要更新控制端：请升级到 2.0 或更高版本"),
])
func theMainWindowSaysWhetherTheControllerKeepsTrying(
    status: ServerConnectionStatus, tone: ServerConnectionStatus.Tone, text: String
) {
    #expect(status.mainWindowRow == (tone, text))
}

// MARK: - The main window's host cards (DKS-544)

/// D8: the permission banner offers 「授权」 first; 「重置并重新授权」 only once 「授权」 did not take effect, and also
/// after a grant that does not let the keyboard capture work.
@Test(.timeLimit(.minutes(1))) @MainActor func accessibilityOffersTheResetOnlyAfterAuthorizing() async throws {
    let access = FakeControllerPermissionAccess(granted: false)
    let fixture = try await ControllerFixture(access: access)
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    #expect(controller.accessibilityActionsOutsideSession == [.authorize])
    // The session window's popover is not the banner: it keeps offering the reset (DKS-545 owns it).
    #expect(controller.accessibilityActions == [.authorize, .resetAccessibility])

    controller.requestAccessibility()
    #expect(controller.accessibilityActionsOutsideSession == [.authorize, .resetAccessibility])
    await controller.resetAccessibility()
    #expect(access.resets == 1)
    #expect(controller.accessibilityActionsOutsideSession == [.authorize, .resetAccessibility])

    // Granted: nothing to do. Revoked later in the same run: the reset stays offered.
    access.accessibilityGranted = true
    try #require(await waitFor(loopbackHangLimit) { controller.accessibilityGranted })
    #expect(controller.accessibilityActionsOutsideSession.isEmpty)
    access.accessibilityGranted = false
    try #require(await waitFor(loopbackHangLimit) { !controller.accessibilityGranted })
    #expect(controller.accessibilityActionsOutsideSession == [.authorize, .resetAccessibility])
}

/// D8: a grant that does not let the keyboard capture work offers the reset in the banner at once.
@Test(.timeLimit(.minutes(1))) @MainActor func bannerOffersTheResetWhenTheGrantDoesNotWork() async throws {
    let keyboard = FakeKeyboardTap()
    keyboard.permitted = false
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    #expect(fixture.controller.keyboardCaptureStatus == .captureFailed)
    #expect(fixture.controller.accessibilityActionsOutsideSession == [.resetAccessibility])
}

/// D6: no 「连接」 for an offline host, a disabled one while connecting has to wait, a prominent one otherwise.
@Test(.timeLimit(.minutes(1))) @MainActor func hostCardConnectButtonFollowsWhatConnectingNeeds() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    func host(_ id: String, online: Bool = true, status: [HostStatus] = []) -> Device {
        Device(role: .host, name: id, installationID: id, online: online, status: status)
    }
    let online = host("mini-1")
    let offline = host("mini-2", online: false)
    let updating = host("mini-3", status: [.updating])
    let locked = host("mini-4", status: [.screenLocked, .localUserActive])
    try await fixture.connection.deliver(SignalingMessage(.deviceList([online, offline, updating, locked])))

    #expect(controller.connectButton(for: online) == .enabled)
    #expect(controller.connectButton(for: offline) == .hidden)
    // Only an update stops connecting; the other labels are hints.
    #expect(controller.connectButton(for: updating) == .disabled)
    #expect(controller.connectButton(for: locked) == .enabled)

    // In a session with one host, the others wait; the host of the session keeps its button.
    try await fixture.startSession()
    try #require(await waitFor(loopbackHangLimit) { controller.state.active })
    #expect(controller.connectButton(for: online) == .enabled)
    #expect(controller.connectButton(for: locked) == .disabled)
    #expect(controller.connectButton(for: offline) == .hidden)
    await controller.disconnect()
    #expect(controller.connectButton(for: locked) == .enabled)

    // A list kept from a lost connection: nobody knows whether the offline host is still offline (DKS-543).
    fixture.connection.finish()
    try #require(await eventually { controller.listedHostsAreStale })
    for card in [online, offline, updating, locked] {
        #expect(controller.connectButton(for: card) == .disabled, "\(card.name)")
    }
}

// MARK: - Session window: control bar, statistics and title (DKS-545)

/// E4: the session window is named after its host from the request on, before the session started, after the host
/// refused it, and while the host is not listed.
@Test(.timeLimit(.minutes(1))) @MainActor func theSessionWindowIsNamedAfterItsHostBeforeAndAfterTheSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    #expect(controller.sessionWindowHostName == nil)
    try #require(await controller.requestSession(with: fixture.host))
    #expect(controller.state == .connecting)
    #expect(controller.sessionHostID == "mini-1")
    #expect(controller.sessionWindowHostName == "Mac mini")

    let renamed = Device(role: .host, name: "书房的 Mac mini", installationID: "mini-1", online: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([renamed])))
    #expect(controller.sessionWindowHostName == "书房的 Mac mini")

    try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostPermissionsMissing)))
    #expect(!controller.state.active)
    #expect(controller.sessionHostID == nil)
    #expect(controller.sessionWindowHostName == "书房的 Mac mini")

    // No longer listed: the name it had when the session was requested.
    try await fixture.connection.deliver(SignalingMessage(.deviceList([])))
    #expect(controller.sessionWindowHostName == "Mac mini")
}

/// E2: the statistics overlay starts with the figures the admin console shows; 「显示全部」 adds the others.
@Test(.timeLimit(.minutes(1))) @MainActor func theStatisticsSummaryHasTheFiguresTheAdminConsoleShows() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(id: "video", timestampSeconds: 10, framesPerSecond: 42, framesDecoded: 80,
                            bytesReceived: 1_000, packetsReceived: 200, packetsLost: 10),
        selectedCandidatePair: .init(localType: .host, remoteType: .serverReflexive, roundTripTimeSeconds: 0.025)
    )
    _ = try #require(await fixture.controller.sampleStatistics())
    fixture.peer.report = PeerStatistics(
        inboundVideo: .init(id: "video", timestampSeconds: 12, framesPerSecond: nil, framesDecoded: 200,
                            bytesReceived: 501_000, packetsReceived: 295, packetsLost: 15, frameWidth: 1280,
                            frameHeight: 720),
        selectedCandidatePair: .init(localType: .host, remoteType: .relay, roundTripTimeSeconds: 0.125)
    )
    let statistics = try #require(await fixture.controller.sampleStatistics())

    let summary = statistics.summaryFields
    #expect(summary.map(\.label) == ["网络往返延迟", "帧率", "码率", "丢包", "连接路径"])
    #expect(summary.map(\.value) == [
        "\(125.formatted()) 毫秒", "\(60.formatted()) 帧/秒", "\(2.formatted()) 兆比特/秒",
        0.05.formatted(.percent.precision(.fractionLength(1))), "中继",
    ])
    let all = statistics.connectionFields(inputEchoRTT: nil)
    let others = statistics.otherConnectionFields(inputEchoRTT: nil)
    #expect(others.map(\.label) == all.map(\.label).filter { !summary.map(\.label).contains($0) })
    #expect(others.count + summary.count == all.count)
    #expect(others.contains { $0.label == "分辨率" && $0.value == "1280 × 720" })
}
