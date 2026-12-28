import AppKit
import CoreMedia
import CoreVideo
import Foundation
@testable import HostCore
import ImageIO
import Network
import OSLog
import RemoteCore
import Synchronization
import Testing
import TestSupport

@Test func hostRegistrationUsesHostRole() {
    let message = HostSignaling.registration(name: "Mac mini", installationID: "host-1")
    #expect(message.payload == .registerHost(name: "Mac mini", installationID: "host-1"))
}

@Test(arguments: [DisconnectReason.peerEnded, .controllerDisconnected, .networkInterrupted])
@MainActor func hostNotifiesOnceWhenControlBeginsAndEnds(reason: DisconnectReason) async throws {
    let notifications = RecordingHostNotifications()
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    let start = SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑"))
    let end = SignalingMessage(.sessionEnded(sessionID: "s", reason: reason))

    try await host.receive(start)
    await peer.onPathChange?(.direct)
    let input = try #require(peer.onInput)
    input(.opened)
    try await host.receive(start)
    await peer.onPathChange?(.connecting)
    await peer.onPathChange?(.relay)
    input(.opened)

    if reason == .networkInterrupted {
        await peer.onPathChange?(.failed)
    } else {
        try await host.receive(end)
    }
    try await host.receive(end)
    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    // An interrupted session names the reason, as the menu and the controller do (DKS-273).
    let ended = reason == .networkInterrupted ? "与控制端 工作电脑 的会话已断开（网络中断）" : "与控制端 工作电脑 的会话已结束"
    #expect(notifications.bodies == ["控制端 工作电脑 正在查看并控制这台 Mac", ended])
}

/// DKS-577: without the controller's name the sentences have no stray space where the name would be.
@Test(arguments: [DisconnectReason.peerEnded, .networkInterrupted])
@MainActor func hostNotificationsAboutAnUnknownControllerHaveNoStraySpace(reason: DisconnectReason) async throws {
    let notifications = RecordingHostNotifications()
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    await peer.onPathChange?(.direct)
    let input = try #require(peer.onInput)
    input(.opened)
    if reason == .networkInterrupted {
        await peer.onPathChange?(.failed)
    } else {
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: reason)))
    }
    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    let ended = reason == .networkInterrupted ? "与未知控制端的会话已断开（网络中断）" : "与未知控制端的会话已结束"
    #expect(notifications.bodies == ["未知控制端正在查看并控制这台 Mac", ended])
}

@Test @MainActor func hostSkipsNotificationWhenPermissionIsRestoredOnTheSameTurn() async throws {
    let notifications = RecordingHostNotifications()
    notifications.authorization = .denied
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    let input = try #require(peer.onInput)
    input(.opened)
    notifications.authorization = .authorized

    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    #expect(notifications.bodies == ["与控制端 工作电脑 的会话已结束"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostMenuShowsTheRoundTripItsOwnStatisticsMeasure() async throws {
    let peer = OfferPeer()
    // The fake capture sends no frames; the check that would report that waits until the session ends.
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        sleepBeforeFrameCheck: { _ in try await Task.sleep(for: .seconds(60)) }, makePeer: { _, _ in peer }, send: { _ in }
    )
    peer.report = PeerStatistics(selectedCandidatePair: .init(
        localType: .host, remoteType: .serverReflexive, roundTripTimeSeconds: 0.0184
    ))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "MacBook")))
    await peer.selectICEPair(.host, .serverReflexive)
    let input = try #require(peer.onInput)
    input(.opened)
    let start = ContinuousClock.now
    #expect(host.menuStatus(goService: .connected, now: start).session.detail == "MacBook · 直连 · 已连接 不到 1 分钟")

    // The host samples its WebRTC statistics every 5 seconds.
    let measured = "MacBook · 直连 · 18 ms · 已连接 不到 1 分钟"
    try await waitFor(timeout: .seconds(8)) { host.menuStatus(goService: .connected, now: start).session.detail == measured }
    #expect(host.menuStatus(goService: .connected, now: start).session.detail == measured)

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    #expect(!host.menuStatus(goService: .connected).session.detail.contains("ms"))
}

@Test @MainActor func hostMenuShowsConnectionInProgressUntilTheSessionPathRecovers() async throws {
    let notifications = RecordingHostNotifications()
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    await peer.selectICEPair(.host, .host)
    let input = try #require(peer.onInput)
    input(.opened)

    // Just short of a minute, so a paused interruption that still counted would show as a whole minute.
    let connectedSample = ContinuousClock.now + .seconds(59)
    let began = "控制端 工作电脑 正在查看并控制这台 Mac"
    #expect(host.menuIcon == .active)
    #expect(host.menuStatus(goService: .connected, now: connectedSample).session.detail == "工作电脑 · 直连 · 已连接 不到 1 分钟")
    try await waitFor { notifications.bodies == [began] }

    peer.selectedPair = nil
    let interruptionBegan = ContinuousClock.now
    await peer.simulateICEInterruption()
    #expect(host.state == .connecting)
    #expect(host.menuIcon == .connecting)
    #expect(host.menuStatus(goService: .connected, now: connectedSample).session.detail == "工作电脑 · 连接中")
    // Cross a displayed second on both sides of a duplicate path-loss event.
    try await Task.sleep(for: .seconds(1))
    await peer.onPathChange?(.connecting)
    try await Task.sleep(for: .seconds(1))
    #expect(notifications.bodies == [began])

    await peer.selectICEPair(.host, .relay)
    let recoveredSample = connectedSample + interruptionBegan.duration(to: .now)
    input(.opened)
    #expect(host.state == .relay)
    #expect(host.menuIcon == .active)
    #expect(host.menuStatus(goService: .connected, now: recoveredSample).session.detail == "工作电脑 · 中继 · 已连接 不到 1 分钟")
    #expect(host.menuStatus(goService: .connected, now: recoveredSample + .seconds(1)).session.detail
            == "工作电脑 · 中继 · 已连接 1 分钟")

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    #expect(notifications.bodies == [began, "与控制端 工作电脑 的会话已结束"])
}

@Test(arguments: [PeerPath.direct, .relay])
@MainActor func hostDoesNotReportAnActiveSessionWhenTransportFailsAfterICE(path: PeerPath) async throws {
    let notifications = RecordingHostNotifications()
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    let reportPath = try #require(peer.onPathChange)
    let input = try #require(peer.onInput)
    await reportPath(path)
    #expect(host.menuIcon == .connecting)
    #expect(host.menuStatus(goService: .connected).session.detail == "工作电脑 · 连接中")

    await reportPath(.failed)
    input(.opened)
    #expect(host.menuIcon == .error)
    #expect(host.menuStatus(goService: .connected).session.detail == "已断开（网络中断）")

    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    #expect(notifications.bodies.isEmpty)
}

@Test @MainActor func hostShowsAnUnknownSessionEndReasonAsAGenericReason() async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    await peer.onPathChange?(.direct)
    let ended = #"{"type":"sessionEnded","sessionId":"s","reason":"controllerQuitUnexpectedly"}"#
    try await host.receive(JSONDecoder().decode(SignalingMessage.self, from: Data(ended.utf8)))
    #expect(host.state == .disconnected(.other))
    let row = host.menuStatus(goService: .connected).session
    #expect(row.detail == "已断开（其他原因）")
    #expect(row.action == .showSessionRecovery("检查主机和控制端的网络连接后，从控制端重新连接。"))
    await host.close()
}

@Test(arguments: [false, true])
@MainActor func hostShowsAnInputChannelErrorWhileVideoIsStillShared(controlBegan: Bool) async throws {
    let notifications = RecordingHostNotifications()
    let capture = Capture()
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    var peers = [peer, nextPeer]
    let host = HostSessionEngine(
        capture: capture, notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peers.removeFirst() }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "s", iceServers: [], controllerName: "工作电脑", controllerInstallationID: "controller-1"
    )))
    await peer.onPathChange?(.direct)
    let input = try #require(peer.onInput)
    if controlBegan { input(.opened) }
    input(.closed)
    input(.opened)
    await peer.onPathChange?(.connecting)
    #expect(host.menuIcon == .error)
    await peer.onPathChange?(.relay)

    #expect(host.menuIcon == .error)
    let row = host.menuStatus(goService: .connected).session
    #expect(row.detail == "工作电脑 暂时不能操作这台 Mac")
    #expect(row.action == .showSessionRecovery(
        "画面可能还在共享。断开后，对方可以从控制端重新连接。", disconnectInstallationID: "controller-1"
    ))
    try capture.expectFrameDelivered(to: peer.video)

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    #expect(host.menuIcon == .idle)
    #expect(host.menuStatus(goService: .connected).session.detail == "空闲 · 会话已结束")
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "next", iceServers: [], controllerInstallationID: "controller-2"
    )))
    input(.closed)
    #expect(host.menuIcon == .connecting)
    nextPeer.onInput?(.closed)
    await host.disconnectController(installationID: "controller-1")
    #expect(host.state == .inputChannelClosed(installationID: "controller-2"))
    await host.disconnectController(installationID: "controller-2")
    #expect(host.state == .disconnected(.peerEnded))

    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    #expect(notifications.bodies == (controlBegan
            ? ["控制端 工作电脑 正在查看并控制这台 Mac", "与控制端 工作电脑 的会话已结束"] : []))
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func hostSkipsNotificationsUnlessAuthorizedAtEventAndDelivery(authorizedAtDelivery: Bool) async throws {
    let notifications = RecordingHostNotifications()
    let delivery = SuspendedAdapterCalls()
    defer { delivery.finishPending() }
    notifications.beforePost = { body in
        if body == "控制端 A 正在查看并控制这台 Mac" { try? await delivery.start() }
    }
    var peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    func connect(_ controller: String) async throws {
        peer = OfferPeer()
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: controller, iceServers: [], controllerName: controller
        )))
        let input = try #require(peer.onInput)
        input(.opened)
    }

    try await connect("A")
    var posts = delivery.started.stream.makeAsyncIterator()
    let first = try #require(await posts.next())

    notifications.authorization = .denied
    await host.disconnect()
    try await connect("B")
    await host.disconnect()
    try await waitFor { host.notificationPermissionStatus == .disabled }
    try #require(host.notificationPermissionStatus == .disabled)

    notifications.authorization = .authorized
    try await connect("C")
    await host.disconnect()
    try await waitFor { host.notificationPermissionStatus == .enabled }
    try #require(host.notificationPermissionStatus == .enabled)

    notifications.authorization = authorizedAtDelivery ? .authorized : .denied
    delivery.finish(first)
    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    var expected = ["控制端 A 正在查看并控制这台 Mac"]
    if authorizedAtDelivery {
        expected += ["控制端 C 正在查看并控制这台 Mac", "与控制端 C 的会话已结束"]
    }
    #expect(notifications.bodies == expected)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostCanBeControlledWithoutNotificationPermission() async throws {
    let notifications = RecordingHostNotifications()
    notifications.authorization = .notDetermined
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(), injectKey: keyboard.post,
        makePeer: { _, _ in peer }, send: { _ in }
    )

    try await waitFor { host.notificationPermissionStatus == .disabled }
    #expect(host.notificationPermissionAction == .authorize)
    #expect(notifications.requests == 0)
    await host.enableNotifications()
    #expect(notifications.requests == 1)
    try await waitFor { host.notificationPermissionAction == .openSettings }
    #expect(host.notificationPermissionAction == .openSettings)
    await host.enableNotifications()
    #expect(notifications.settingsOpened == 1)

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    await peer.onPathChange?(.direct)
    let input = try #require(peer.onInput)
    input(.opened)
    #expect(host.menuIcon == .active)
    input(.message(InputMessage(1, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    #expect(keyboard.posted.map(\.code) == ["KeyA"])
    await host.disconnect()
    #expect(host.state == .disconnected(.peerEnded))

    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)
    #expect(notifications.bodies.isEmpty)
}

@Test(arguments: [false, true])
@MainActor func hostMenuTracksSessionIconAndElapsedTime(inputOpensBeforePath: Bool) async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: { _ in }
    )
    let start = SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑"))

    #expect(host.menuIcon == .idle)
    #expect(host.menuStatus(goService: .connected).session.detail == "空闲")

    try await host.receive(start)
    #expect(host.menuIcon == .connecting)
    #expect(host.menuStatus(goService: .connected).session.detail == "工作电脑 · 连接中")

    let input = try #require(peer.onInput)
    if inputOpensBeforePath {
        input(.opened)
        #expect(host.menuIcon == .connecting)
        #expect(host.menuStatus(goService: .connected).session.detail == "工作电脑 · 连接中")
        await peer.onPathChange?(.direct)
    } else {
        await peer.onPathChange?(.direct)
        #expect(host.menuIcon == .connecting)
        input(.opened)
    }
    let now = ContinuousClock.now
    #expect(host.menuIcon == .active)
    #expect(host.menuStatus(goService: .connected, now: now + .seconds(65)).session.detail
            == "工作电脑 · 直连 · 已连接 1 分钟")
    await peer.onPathChange?(.relay)
    #expect(host.menuIcon == .active)
    #expect(host.menuStatus(goService: .connected, now: now + .seconds(125)).session.detail
            == "工作电脑 · 中继 · 已连接 2 分钟")

    await host.disconnect()
    #expect(host.menuIcon == .idle)
    #expect(host.menuStatus(goService: .connected).session.detail == "空闲 · 会话已结束")

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    await peer.onPathChange?(.failed)
    #expect(host.menuIcon == .error)
    let error = host.menuStatus(goService: .connected).session
    #expect(error.detail == "已断开（网络中断）")
    #expect(error.action == .showSessionRecovery("检查主机和控制端的网络连接后，从控制端重新连接。"))
}

/// What the Go service sends to start a session.
private func goSessionStart(_ id: String, iceServers: [ICEServer] = []) -> SignalingMessage {
    SignalingMessage(.sessionStarted(
        sessionID: id, iceServers: iceServers, controllerName: "工作电脑", controllerInstallationID: "controller-1"
    ))
}

/// Whether the engine logged `message` since `date`, as a diagnostics export reads the log.
/// Tests run in parallel, so other sessions' lines may arrive first.
private func loggedSession(_ message: String, since date: Date) async throws -> Bool {
    let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", "com.dkeepersun.macdesktop.host", "session")
    for _ in 0..<50 {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        if try store.getEntries(at: store.position(date: date), matching: predicate)
            .contains(where: { ($0 as? OSLogEntryLog)?.composedMessage == message }) { return true }
        try await Task.sleep(for: .milliseconds(100))
    }
    return false
}

@Test(arguments: [false, true])
@MainActor func hostNamesTheRelayWhenICEFailsBeforeTheInputChannelOpens(issuesRelay: Bool) async throws {
    let since = Date.now
    let peer = OfferPeer()
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: connection.send
    )
    let relay = [ICEServer(urls: ["turn:relay.example.test:3478"], username: "u", credential: "c")]
    try await host.receive(goSessionStart("s", iceServers: issuesRelay ? relay : []))
    await peer.onPathChange?(.iceFailed)

    let reason: DisconnectReason = issuesRelay ? .relayUnreachable : .relayNotConfigured
    #expect(host.state == .disconnected(reason))
    #expect(host.menuIcon == .error)
    let row = host.menuStatus(goService: .connected).session
    #expect(row.detail == SessionState.disconnected(reason).label)
    #expect(row.action == .showSessionRecovery(issuesRelay
        ? "直连和 TURN 中继都不通。请管理员确认 TURN 中继在运行、端口可达后，从控制端重新连接。"
        : "直连不通，Go 服务也没有配置 TURN 中继。请管理员为 Go 服务配置 TURN 中继后，从控制端重新连接。"))
    try await waitFor { connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "s", reason: reason))) }
    #expect(try await loggedSession("Session ended reason=\(reason.rawValue)", since: since))

    // Registering again reports the same reason.
    let next = HostSignalingConnection()
    next.incoming.continuation.finish()
    try? await host.runSignaling(on: next, name: "Mac mini", installationID: "host-1")
    #expect(next.sent.first?.sessionResume == SessionResume(
        sessionID: "s", peerInstallationID: "controller-1", endReason: reason
    ))
}

@Test @MainActor func hostKeepsNetworkInterruptedWhenICEFailsAfterTheInputChannelOpened() async throws {
    let since = Date.now
    let peer = OfferPeer()
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: connection.send
    )
    try await host.receive(goSessionStart("s"))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    await peer.onPathChange?(.iceFailed)
    // The controller reconnects; its 60-second budget decides what the user reads.
    #expect(host.state == .disconnected(.networkInterrupted))
    try await waitFor {
        connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "s", reason: .networkInterrupted)))
    }

    // The controller's explicit end replaces the provisional reason: still one disconnect in the log.
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    #expect(host.state == .disconnected(.peerEnded))
    #expect(try await loggedSession("Session end reason corrected from=networkInterrupted reason=peerEnded", since: since))
}

@Test @MainActor func hostLeavesAFailedReconnectAttemptToTheController() async throws {
    let peer = OfferPeer()
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: connection.send
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "attempt", iceServers: [], controllerInstallationID: "controller-1", reconnecting: true
    )))
    await peer.onPathChange?(.iceFailed)
    #expect(host.state == .disconnected(.networkInterrupted))
    try await waitFor {
        connection.sent.contains(SignalingMessage(.sessionEnded(sessionID: "attempt", reason: .networkInterrupted)))
    }
}

@Test @MainActor func hostShowsTheRelayReasonTheControllerReports() async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(goSessionStart("s"))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .relayNotConfigured)))
    #expect(host.state == .disconnected(.relayNotConfigured))
    #expect(host.menuStatus(goService: .connected).session.detail
            == "已断开（无法建立连接：直连不通，Go 服务没有配置 TURN 中继）")
}

@Test @MainActor func hostMenuNamesMissingPermissionsAndLinksToPermissionSettings() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    let notifications = RecordingHostNotifications()
    notifications.authorization = .denied
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: access,
        makePeer: { _, _ in OfferPeer() }, send: { _ in }
    )
    try await waitFor { host.notificationPermissionStatus == .disabled }
    let missing = host.menuStatus(goService: .connected).permissions
    #expect(missing.detail == "屏幕录制未授权、辅助功能未授权、通知未授权")
    #expect(missing.action == .openPermissions)
    // The menu lists each permission below the row (DKS-547).
    #expect(host.menuStatus(goService: .connected).showsPermissionDetails)

    access.screenRecordingGranted = true
    access.accessibilityGranted = true
    notifications.authorization = .authorized
    await host.enableNotifications()
    try await waitFor { host.menuStatus(goService: .connected).permissions.detail == "全部正常" }
    #expect(host.menuStatus(goService: .connected).permissions.action == nil)
    #expect(!host.menuStatus(goService: .connected).showsPermissionDetails)
    #expect(host.notificationPermissionAction == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostMenuShowsGoServiceLossAndRecovery() async throws {
    let initial = HostSignalingConnection()
    let unreachable = HostSignalingConnection()
    let recovered = HostSignalingConnection()
    let backoff = SuspendedAdapterCalls()
    let registration = SuspendedAdapterCalls()
    initial.beforeReturningFromSend = { _ in try await registration.start() }
    recovered.beforeReturningFromSend = { _ in try await registration.start() }
    recovered.afterReceiving = { throw SignalingExit.replaced }
    let failure = URLError(.cannotConnectToHost)
    unreachable.beforeReturningFromSend = { _ in throw failure }
    var sockets = [initial, unreachable, recovered].makeIterator()
    let signaling = HostSignaling(sleep: { _ in
        try await backoff.start()
    })
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        makePeer: { _, _ in OfferPeer() }, send: signaling.send
    )
    defer {
        initial.incoming.continuation.finish()
        recovered.incoming.continuation.finish()
        registration.finishPending()
        backoff.finishPending()
    }

    signaling.connect(engine: host, name: "主机", installationID: "h") { sockets.next() }
    var writes = registration.started.stream.makeAsyncIterator()
    let sent = try #require(await writes.next())
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == "正在连接")
    registration.finish(sent)
    try await waitFor { signaling.connectionState == .connected }
    try #require(host.menuStatus(goService: signaling.connectionState).goService.detail == "已连接")
    #expect(host.menuStatus(goService: signaling.connectionState).goService.action == nil)

    var retries = backoff.started.stream.makeAsyncIterator()
    initial.incoming.continuation.finish()
    let first = try #require(await retries.next())
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == "正在重连 · 上次：网络连接已中断")
    #expect(host.menuStatus(goService: signaling.connectionState).goService.action == .retryGoService)

    backoff.finish(first)
    let second = try #require(await retries.next())
    // The kind in Chinese, not the system's wording (DKS-541).
    let retrying = "正在重连 · 上次：Go 服务拒绝连接"
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == retrying)
    #expect(host.menuStatus(goService: signaling.connectionState).goService.action == .retryGoService)

    backoff.finish(second)
    let retryWrite = try #require(await writes.next())
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == retrying)
    registration.finish(retryWrite)
    try await waitFor { signaling.connectionState == .connected }
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == "已连接")

    recovered.incoming.continuation.finish()
    try await waitFor { signaling.connectionState == .unavailable(reason: "同一主机已从另一处连接") }
    #expect(host.menuStatus(goService: signaling.connectionState).goService.detail == "连不上 · 同一主机已从另一处连接")
    await signaling.shutdown(engine: host)
}

@Test @MainActor func quittingHostCompletesDisconnectNotificationAndVideoSummary() async throws {
    let notifications = RecordingHostNotifications()
    let peer = OfferPeer()
    var videoLogs: [String] = []
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        logVideoDiagnostics: { videoLogs.append($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    notifications.beforePost = { body in
        if body == "与控制端 工作电脑 的会话已结束" { try? await Task.sleep(for: .milliseconds(250)) }
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    let input = try #require(peer.onInput)
    input(.opened)
    try await waitFor { notifications.bodies.count == 1 }
    peer.report = PeerStatistics(outboundVideo: .init(
        id: "video", timestampSeconds: 2, framesEncoded: 30, totalEncodeTime: 0.12, bytesSent: 1_000,
        encoderImplementation: "VideoToolbox"
    ))

    let signaling = HostSignaling()
    await signaling.shutdown(engine: host)

    #expect(host.state == .disconnected(.hostDisconnected))
    #expect(notifications.bodies == ["控制端 工作电脑 正在查看并控制这台 Mac", "与控制端 工作电脑 的会话已结束"])
    #expect(peer.closed)
    let summary = try #require(videoLogs.last)
    #expect(summary.contains("会话汇总"))
    #expect(summary.contains("平均编码耗时：4 ms"))
}

/// Each shutdown step waits for the injected one-second budget and no longer, so a stuck end notification or a
/// signaling close that ignores cancellation cannot keep the host from quitting.
@Test(.timeLimit(.minutes(1))) @MainActor func quittingHostGivesEachStuckShutdownStepItsOneSecondBudget() async throws {
    let budgets = SuspendedAdapterCalls()
    let stuck = SuspendedAdapterCalls()
    var budgetsRequested: [Duration] = []
    let signaling = HostSignaling()
    signaling.shutdownStepSleep = { budget in
        budgetsRequested.append(budget)
        try await budgets.start()
    }
    let notifications = RecordingHostNotifications()
    notifications.beforePost = { body in
        if body == "与控制端 工作电脑 的会话已结束" { try? await stuck.start() }
    }
    let socket = HostSignalingConnection()
    var closes = 0
    socket.beforeClosing = {
        closes += 1
        try? await stuck.start()
    }
    let peer = OfferPeer()
    let host = HostSessionEngine(
        capture: Capture(), notifications: notifications, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: signaling.send
    )
    defer {
        budgets.finishPending()
        stuck.finishPending()
    }
    signaling.connect(engine: host, name: "主机", installationID: "h") { socket }
    try await waitFor { signaling.connectionState == .connected }
    try #require(signaling.connectionState == .connected)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    peer.onInput?(.opened)
    try await waitFor { notifications.bodies.count == 1 }
    try #require(notifications.bodies.count == 1)

    var finished = false
    let shutdown = Task {
        await signaling.shutdown(engine: host)
        finished = true
    }
    var stuckSteps = stuck.started.stream.makeAsyncIterator()
    var budgetStarts = budgets.started.stream.makeAsyncIterator()

    // The end notification is stuck: quitting waits for its budget before closing signaling.
    _ = try #require(await stuckSteps.next())
    let notificationBudget = try #require(await budgetStarts.next())
    #expect(budgetsRequested == [.seconds(1)])
    try await Task.sleep(for: .milliseconds(50))
    #expect(!finished)
    #expect(closes == 0)
    budgets.finish(notificationBudget)

    // The close is stuck as well and gets a budget of its own; quitting returns once that budget ends.
    _ = try #require(await stuckSteps.next())
    let closeBudget = try #require(await budgetStarts.next())
    #expect(budgetsRequested == [.seconds(1), .seconds(1)])
    #expect(closes == 1)
    try await Task.sleep(for: .milliseconds(50))
    #expect(!finished)
    budgets.finish(closeBudget)
    await shutdown.value
    #expect(finished)
}

@MainActor private final class RecordingHostNotifications: HostNotificationAccess {
    var authorization = HostNotificationAuthorization.authorized
    var bodies: [String] = []
    var requests = 0
    var settingsOpened = 0
    var beforePost: (String) async -> Void = { _ in }

    func readAuthorization(_ completion: @escaping @Sendable (HostNotificationAuthorization) -> Void) {
        completion(authorization)
    }

    func requestAuthorization() async {
        requests += 1
        authorization = .denied
    }

    func openSettings() { settingsOpened += 1 }
    func post(body: String) async {
        await beforePost(body)
        bodies.append(body)
    }
}

@Test(arguments: [
    ("(RTCVideoEncoderH264.mm:736): Compression session created with hw accl enabled\n" as String?,
     VideoEncoderAcceleration.hardware, "硬件"),
    ("(RTCVideoEncoderH264.mm:738): Compression session created with hw accl disabled\n", .software, "软件"),
    (nil, .unknown, "未知"),
])
@MainActor func hostReportsVideoToolboxAccelerationFromTheEncoderLog(
    encoderLine: String?, acceleration: VideoEncoderAcceleration, label: String
) async throws {
    let notices = Mutex<[String]>([])
    let encoderLog = VideoEncoderLog { line in notices.withLock { $0.append(line) } }
    let peer = OfferPeer()
    peer.encoderLog = encoderLog
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), logVideoDiagnostics: { logs.append($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "encoder-status", iceServers: [])))

    encoderLog.receive("(ice.cc:10): Unrelated WebRTC Info log")
    if let encoderLine { encoderLog.receive(encoderLine) }
    await host.close()

    #expect(peer.encoderAcceleration == acceleration)
    #expect(try #require(logs.last).contains("编码器：\(label)"))
    #expect(notices.withLock { $0.count } == (encoderLine == nil ? 0 : 1))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSummarizesFinalRTPBeforeTheFirstPeriodicSample() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let power = RecordingHostPower()
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: capture, power: power, access: grantedHostPermissions(),
        logVideoDiagnostics: { logs.append($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "short-session", iceServers: [])))
    peer.report = PeerStatistics(outboundVideo: .init(
        id: "video", timestampSeconds: 2, framesEncoded: 30, totalEncodeTime: 0.12, bytesSent: 1_000,
        encoderImplementation: "VideoToolbox"
    ))
    capture.frameCounts = .init(delivered: 30, idle: 5)
    let sink = try #require(capture.sink)
    let buffer = try testVideoBuffer()
    sink.capture(buffer, timestampNanoseconds: 1)
    peer.beforeFinalStatistics = {
        #expect(!peer.closed)
        #expect(power.events == [.preventSystemSleep, .declareUserActivity, .preventDisplaySleep, .allowDisplaySleep])
        #expect(!sink.capture(buffer, timestampNanoseconds: 2))
        #expect(peer.video.frameCount == 1)
    }
    await host.close()

    let summary = try #require(logs.last)
    #expect(peer.closed)
    #expect(peer.videoDiagnostics.isEmpty)
    #expect(summary.contains("会话汇总"))
    #expect(summary.contains("静止跳过帧：5"))
    #expect(summary.contains("平均编码耗时：4 ms"))
    #expect(summary.contains("编码器实现：VideoToolbox"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostClosesWhileAnAdmittedFrameIsStillInTheCaptureAdapter() async throws {
    let entered = AsyncStream.makeStream(of: Void.self)
    let release = DispatchSemaphore(value: 0)
    let stalled = Mutex(false)
    let peer = OfferPeer(video: VideoSink(beforeCapture: {
        entered.continuation.finish()
        if release.wait(timeout: .now() + .seconds(2)) == .timedOut {
            stalled.withLock { $0 = true }
        }
    }))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "closing", iceServers: [])))
    let sink = try #require(capture.sink)
    let frame = Task.detached {
        sink.capture(try testVideoBuffer(), timestampNanoseconds: 1)
    }
    var admissions = entered.stream.makeAsyncIterator()
    _ = await admissions.next()

    await host.close()

    #expect(peer.closed)
    #expect(!stalled.withLock { $0 })
    release.signal()
    #expect(try await frame.value)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostLogsAndSendsVideoDiagnosticsWhenTheSessionIsActive() async throws {
    let peer = OfferPeer()
    peer.encoderLog = VideoEncoderLog { _ in }
    let capture = Capture()
    let log = AsyncStream.makeStream(of: String.self)
    defer { log.continuation.finish() }
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        logVideoDiagnostics: { log.continuation.yield($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    peer.hasInputBufferCapacity = false
    peer.report = PeerStatistics(outboundVideo: .init(
        id: "video", timestampSeconds: 5, framesSent: 0, framesEncoded: 0, totalEncodeTime: 0, bytesSent: 1_250_000
    ))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "diagnostics", iceServers: [])))
    var messages = log.stream.makeAsyncIterator()
    let empty = try #require(await messages.next())
    #expect(empty.contains("平均编码耗时：—"))
    let firstBitrate = try #require(empty.components(separatedBy: " | ").first { $0.hasPrefix("实际发送码率：") })
    #expect(firstBitrate.hasSuffix(" Mb/s"))
    #expect(peer.videoDiagnostics.isEmpty)

    peer.hasInputBufferCapacity = true
    try await waitFor(timeout: .seconds(1)) { !peer.videoDiagnostics.isEmpty }
    #expect(peer.videoDiagnostics.count == 1)
    #expect(peer.videoDiagnostics.first?.encodeMilliseconds == nil)
    peer.encoderLog?.receive("Compression session created with hw accl enabled")
    peer.report = PeerStatistics(
        outboundVideo: .init(
            id: "video", timestampSeconds: 10, framesSent: 250,
            framesEncoded: 250, totalEncodeTime: 1.5, bytesSent: 2_500_000,
            targetBitrate: 3_000_000, qualityLimitationReason: "cpu",
            qualityLimitationDurations: ["cpu": 1.25, "none": 3.75],
            encoderImplementation: "VideoToolbox", powerEfficientEncoder: true, largestKeyFrameBytes: 44_032
        ),
        selectedCandidatePair: .init(
            localType: .host, remoteType: .host, roundTripTimeSeconds: 0.01, localNetworkInterface: .wifi
        )
    )
    capture.frameCounts = .init(delivered: 250, idle: 20)
    let sampled = try #require(await messages.next())
    let sent = try #require(peer.videoDiagnostics.last)
    #expect(sampled.contains("VideoToolbox"))
    #expect(sampled.contains("最大关键帧：44032 B"))
    #expect(host.sessionDiagnosticsText?.contains("最大关键帧：44032 B") == true)
    #expect(sent.captureFramesPerSecond.map { $0 > 0 } == true)
    #expect(sent.idleFrames == 20)
    #expect(sent.sendFramesPerSecond == 50)
    #expect(sent.encodeMilliseconds == 6)
    #expect(sent.bitrateBitsPerSecond == 2_000_000)
    #expect(sent.targetBitrateBitsPerSecond == 3_000_000)
    #expect(sent.qualityLimitationReason == "cpu")
    #expect(sent.qualityLimitationDurationsSeconds == ["cpu": 1.25, "none": 3.75])
    #expect(sent.powerEfficientEncoder == true)
    #expect(sent.encoderAcceleration == .hardware)
    #expect(sent.networkInterface == .wifi)

    peer.report = PeerStatistics()
    capture.frameCounts = .init(delivered: 260, idle: 23)
    await host.close()
    let summary = try #require(await messages.next())
    #expect(summary.contains("会话汇总"))
    #expect(summary.contains("静止跳过帧：23"))
    #expect(host.sessionDiagnosticsText?.contains("静止跳过帧：23") == true)
    #expect(summary.contains("平均编码耗时：6 ms"))
    #expect(summary.contains("最大关键帧：44032 B"))
}

@Test @MainActor func hostPreventsSystemIdleSleepUntilItQuits() async {
    let power = RecordingHostPower()
    let signaling = HostSignaling()
    let host = HostSessionEngine(
        capture: Capture(), power: power, access: grantedHostPermissions(),
        makePeer: { _, _ in OfferPeer() }, send: signaling.send
    )
    #expect(power.events == [.preventSystemSleep])

    await host.close()
    #expect(power.events == [.preventSystemSleep])

    await signaling.shutdown(engine: host)
    await signaling.shutdown(engine: host)
    #expect(power.events == [.preventSystemSleep, .allowSystemSleep])
}

private enum SessionPowerEnd: CaseIterable {
    case remoteEnd, localEnd, signalingLost, peerFailed, quit
}

@Test(arguments: SessionPowerEnd.allCases)
@MainActor private func hostKeepsDisplayAwakeUntilSessionEnds(ending: SessionPowerEnd) async throws {
    let power = RecordingHostPower()
    let peer = OfferPeer()
    let capture = Capture()
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: capture, power: power, access: grantedHostPermissions(),
        makePeer: { _, _ in peer }, send: connection.send
    )
    let active: [RecordingHostPower.Event] = [.preventSystemSleep, .declareUserActivity, .preventDisplaySleep]
    capture.begin = { #expect(power.events == active) }
    let start = SignalingMessage(.sessionStarted(sessionID: "active", iceServers: []))

    try await host.receive(start)
    try await host.receive(start)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "duplicate", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "stale", reason: .peerEnded)))
    #expect(power.events == active)

    switch ending {
    case .remoteEnd:
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "active", reason: .controllerDisconnected)))
    case .localEnd:
        await host.disconnect()
    case .signalingLost:
        connection.incoming.continuation.finish()
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    case .peerFailed:
        await peer.onPathChange?(.failed)
    case .quit:
        await HostSignaling().shutdown(engine: host)
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "late", iceServers: [])))
    }

    var ended = active + [.allowDisplaySleep]
    if ending == .quit { ended.append(.allowSystemSleep) }
    #expect(power.events == ended)

    await host.close()
    #expect(power.events == ended)
}

@MainActor private final class RecordingHostPower: HostPowerManagement {
    enum Event: Equatable {
        case preventSystemSleep, allowSystemSleep
        case declareUserActivity, preventDisplaySleep, allowDisplaySleep
    }

    private(set) var events: [Event] = []

    func preventSystemSleep() { events.append(.preventSystemSleep) }
    func allowSystemSleep() { events.append(.allowSystemSleep) }
    func declareUserActivity() { events.append(.declareUserActivity) }
    func preventDisplaySleep() { events.append(.preventDisplaySleep) }
    func allowDisplaySleep() { events.append(.allowDisplaySleep) }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostStartsSharingDisplayAndSendsOffer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var configuredServers: [ICEServer]?
    var configuredCodec: VideoCodec?
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { servers, codec in
        configuredServers = servers
        configuredCodec = codec
        return peer
    }, send: { sent.append($0) })

    let servers = [ICEServer(urls: ["stun:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: servers)))

    #expect(sent == [SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer"))])
    #expect(configuredServers == servers)
    #expect(configuredCodec == .h264)
    try capture.expectFrameDelivered(to: peer.video)
    #expect(peer.channelLabels.sorted() == ["input", "pointer", "transfer"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsOnlyTheLatestSnapshotAfterQueuedInputResults() async throws {
    let peer = OfferPeer()
    peer.acceptsVideoDiagnostics = false
    var rejectEchoes = true
    var rejectedEchoes = 0
    peer.acceptsEcho = { _ in
        if rejectEchoes {
            rejectedEchoes += 1
            return false
        }
        // An accepted input result leaves bytes in the DataChannel buffer.
        peer.acceptsVideoDiagnostics = false
        return true
    }
    let capture = Capture()
    let log = AsyncStream.makeStream(of: String.self)
    defer { log.continuation.finish() }
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(), injectKey: { _ in true },
        logVideoDiagnostics: { log.continuation.yield($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "diagnostics-priority", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("KeyA"))))
    deliver(.message(InputMessage(2, .keyUp("KeyA"))))

    var samples = log.stream.makeAsyncIterator()
    capture.frameCounts = .init(idle: 1)
    _ = try #require(await samples.next())
    capture.frameCounts = .init(idle: 4)
    _ = try #require(await samples.next())
    #expect(peer.videoDiagnostics.isEmpty)

    peer.acceptsVideoDiagnostics = true
    let previousRejections = rejectedEchoes
    try await waitFor(timeout: .seconds(1)) { rejectedEchoes > previousRejections }
    #expect(rejectedEchoes > previousRejections)
    #expect(peer.videoDiagnostics.isEmpty)

    rejectEchoes = false
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])
    #expect(peer.videoDiagnostics.isEmpty)

    peer.acceptsVideoDiagnostics = true
    try await waitFor(timeout: .seconds(1)) { !peer.videoDiagnostics.isEmpty }
    #expect(peer.videoDiagnostics.map(\.idleFrames) == [3])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostDiscardsBlockedDiagnosticsOnClose(closingChannel: Bool) async throws {
    let peer = OfferPeer()
    peer.acceptsVideoDiagnostics = false
    let log = AsyncStream.makeStream(of: String.self)
    defer { log.continuation.finish() }
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        logVideoDiagnostics: { log.continuation.yield($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "diagnostics-close", iceServers: [])))
    var samples = log.stream.makeAsyncIterator()
    _ = try #require(await samples.next())
    #expect(peer.videoDiagnostics.isEmpty)

    if closingChannel {
        let deliver = try #require(peer.onInput)
        deliver(.closed)
    } else {
        await host.close()
    }
    peer.acceptsVideoDiagnostics = true
    try await Task.sleep(for: .milliseconds(150))
    #expect(peer.videoDiagnostics.isEmpty)
    await host.close()
}

@Test(arguments: [
    (CGSize(width: 1920, height: 1080), CGSize(width: 1920, height: 1080)),
    (CGSize(width: 3840, height: 2160), CGSize(width: 1920, height: 1080)),
    (CGSize(width: 3840, height: 1600), CGSize(width: 1920, height: 800)),
    (CGSize(width: 1080, height: 1920), CGSize(width: 606, height: 1080)),
])
@MainActor func hostConfiguresLANVideo(displayPixels: CGSize, expectedPixels: CGSize) async throws {
    let peer = OfferPeer()
    let capture = Capture()
    capture.mainDisplay = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 960, height: 540), pixelSize: displayPixels
    )
    var codec: VideoCodec?
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, requestedCodec in
        codec = requestedCodec
        return peer
    }, send: { _ in })

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session", iceServers: [])))

    #expect(codec == .h264)
    #expect(capture.outputSize == expectedPixels)
    #expect(capture.videoConfiguration?.maximumWidth == 1920)
    #expect(capture.videoConfiguration?.maximumHeight == 1080)
    #expect(capture.videoConfiguration?.framesPerSecond == 60)
    #expect(peer.videoConfiguration?.framesPerSecond == 60)
    #expect(peer.videoConfiguration?.maximumBitrateBitsPerSecond == 15_000_000)
    #expect(peer.videoConfiguration?.degradationPreference == .maintainResolution)
}

@Test @MainActor func hostQueuesEarlyICEUntilAnswerAndIgnoresOtherSessions() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    let candidate = ICECandidate(candidate: "valid-candidate", sdpMid: "0", sdpMLineIndex: 0)
    let other = ICECandidate(candidate: "other-candidate", sdpMid: "0", sdpMLineIndex: 0)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "old-session", candidate: other)))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    try await host.receive(SignalingMessage(.answer(sessionID: "old-session", sdp: "old-answer")))
    #expect(peer.steps.isEmpty)

    try await host.receive(SignalingMessage(.answer(sessionID: "session-1", sdp: "remote-answer")))
    try await waitFor { !peer.appliedCandidates.isEmpty }
    #expect(peer.appliedCandidates == [candidate])
    #expect(peer.steps == ["remote-answer", "valid-candidate"])
    await host.close()
}

@Test @MainActor func hostStopsCaptureAndClosesPeerWhenSessionEnds() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    try await waitFor { capture.sink == nil && peer.closed }
    #expect(capture.sink == nil)
    #expect(peer.closed)
    #expect(peer.steps.last == "close")
}

@Test @MainActor func hostRequestsTheStaticDisplayAgainOnlyAfterICERecovers() async throws {
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    capture.onStaticRefresh = { output.refreshAfterInterruption() }
    let idle = try screenSample(.idle, at: .invalid)

    peer.onICEConnectivityChange?(.restored)
    #expect(peer.video.frameCount == 0)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    peer.video.dropsVideo.withLock { $0 = true }
    for _ in 0..<5 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.frameCount == 6)
    #expect(peer.video.receivedFrameCount == 1)

    peer.onICEConnectivityChange?(.disconnected)
    #expect(peer.video.frameCount == 6)
    peer.video.dropsVideo.withLock { $0 = false }
    clock.advance(by: .milliseconds(150))
    let recoveredAt = clock.now()
    peer.onICEConnectivityChange?(.restored)
    // The resend is immediate, so the capture clock stays still; the long wait only guards against a hang.
    try await waitFor(timeout: .seconds(15)) { peer.video.receivedFrameCount == 2 }
    try #require(peer.video.receivedFrameCount == 2)
    let receipt = try #require(peer.video.latestReceipt)
    #expect(receipt.time == recoveredAt)
    #expect(receipt.keyFrame)
    #expect(receipt.pixel == 42)
    peer.onICEConnectivityChange?(.restored)
    #expect(peer.video.frameCount == 7)

    let oldCallback = peer.onICEConnectivityChange
    await host.close()
    oldCallback?(.disconnected)
    oldCallback?(.restored)
    #expect(peer.video.frameCount == 7)
}

@Test @MainActor func hostResendsAnUndeliveredStaticRefinementWhileICEStaysConnected() async throws {
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now, confirmsRefinementDelivery: true))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    peer.onICEConnectivityChange?(.restored)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))

    peer.video.dropsVideo.withLock { $0 = true }
    for _ in 0..<5 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.frameCount == 6)
    #expect(peer.video.receivedFrameCount == 1)

    clock.advance(by: .milliseconds(150))
    peer.video.dropsVideo.withLock { $0 = false }
    let recoveredAt = clock.now()
    for _ in 0..<10 where peer.video.receivedFrameCount == 1 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.receivedFrameCount == 2)
    let receipt = try #require(peer.video.latestReceipt)
    let delay = recoveredAt.duration(to: receipt.time)
    #expect(delay > .zero && delay <= .seconds(1))
    #expect(receipt.keyFrame)
    #expect(receipt.pixel == 42)

    // The resent key frame is refined again; the final refinement's receipt ends the retries.
    for _ in 0..<10 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.receipts.dropFirst().map(\.keyFrame) == [true, false, false])
    #expect(peer.video.receipts.allSatisfy { $0.pixel == 42 })
    clock.advance(by: .seconds(30))
    output.receiveScreenSample(idle)
    #expect(peer.video.receivedFrameCount == 4)
    await host.close()
}

@Test @MainActor func hostResendsTheStaticDisplayWhenOnlyAnEarlierRefinementWasDelivered() async throws {
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now, confirmsRefinementDelivery: true))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    peer.onICEConnectivityChange?(.restored)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))

    // The first, still coarse refinement reaches the controller; the finer ones are lost.
    clock.advance(by: .milliseconds(90))
    output.receiveScreenSample(idle)
    #expect(peer.video.receivedFrameCount == 2)
    peer.video.dropsVideo.withLock { $0 = true }
    for _ in 0..<4 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.frameCount == 6)
    #expect(peer.video.receivedFrameCount == 2)

    peer.video.dropsVideo.withLock { $0 = false }
    let recoveredAt = clock.now()
    for _ in 0..<10 where peer.video.receivedFrameCount == 2 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.receivedFrameCount == 3)
    let receipt = try #require(peer.video.latestReceipt)
    #expect(recoveredAt.duration(to: receipt.time) <= .seconds(1))
    #expect(receipt.keyFrame)
    #expect(receipt.pixel == 42)

    for _ in 0..<10 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.receipts.dropFirst(2).map(\.keyFrame) == [true, false, false])
    clock.advance(by: .seconds(30))
    output.receiveScreenSample(idle)
    #expect(peer.video.receivedFrameCount == 5)
    await host.close()
}

@Test @MainActor func hostDoesNotResendRefinementsSentBeforeTheControllerCouldConfirmThem() async throws {
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    peer.onICEConnectivityChange?(.restored)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<5 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.receivedFrameCount == 6)

    // On a long round trip the receipt channel opens after the startup refinements were already delivered.
    peer.video.confirmsDelivery.withLock { $0 = true }
    for _ in 0..<30 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.frameCount == 6)
    await host.close()
}

@Test @MainActor func hostStopsResendingTheStaticDisplayWhenNoReceiptArrives() async throws {
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now, confirmsRefinementDelivery: true))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    peer.onICEConnectivityChange?(.restored)
    peer.video.dropsVideo.withLock { $0 = true }
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))

    // Retries cover a loss too short for ICE to notice; a longer one ends with ICE recovery instead.
    for _ in 0..<100 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    let sent = peer.video.frameCount
    #expect(sent == 1 + 5 + 8 * 3)
    for _ in 0..<300 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    #expect(peer.video.frameCount == sent)

    peer.video.dropsVideo.withLock { $0 = false }
    output.refreshAfterInterruption()
    try await waitFor(timeout: .seconds(15)) { peer.video.receivedFrameCount == 1 }
    #expect(peer.video.latestReceipt?.keyFrame == true)
    await host.close()
}

@Test(.timeLimit(.minutes(1)))
@MainActor func hostResendsTheStaticDisplayAfterICERecoversWhileSignalingIsDown() async throws {
    let original = HostSignalingConnection()
    let restored = HostSignalingConnection()
    var sockets = [original, restored].makeIterator()
    let retry = AsyncStream<Void>.makeStream()
    var retries: [Duration] = []
    let signaling = HostSignaling(sleep: { delay in
        retries.append(delay)
        var waiting = retry.stream.makeAsyncIterator()
        _ = await waiting.next()
    })
    let clock = CaptureClock()
    let peer = OfferPeer(video: VideoSink(now: clock.now))
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: signaling.send)
    defer {
        retry.continuation.finish()
        original.incoming.continuation.finish()
        restored.incoming.continuation.finish()
    }
    signaling.connect(engine: host, name: "mini", installationID: "host-1") { sockets.next() }
    original.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor(timeout: .seconds(15)) { original.sent.last?.kind == .offer }
    let probe = SignalingMessage(.inputChannelProbe(sessionID: "original"))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.incoming.continuation.yield(probe)
    try await waitFor(timeout: .seconds(15)) {
        original.sent.last == SignalingMessage(.inputChannelReady(sessionID: "original"))
    }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: try #require(capture.sink), now: clock.now)
    capture.onStaticRefresh = { output.refreshAfterInterruption() }
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    #expect(peer.video.receivedFrameCount == 1)

    // DKS-252 keeps the peer while signaling reconnects; an ICE blip in that window still refreshes the picture.
    original.incoming.continuation.finish()
    try await waitFor(timeout: .seconds(15)) { !retries.isEmpty }
    peer.onICEConnectivityChange?(.disconnected)
    peer.onICEConnectivityChange?(.restored)
    try await waitFor(timeout: .seconds(15)) { peer.video.receivedFrameCount == 2 }
    #expect(peer.video.latestReceipt?.keyFrame == true)
    #expect(peer.video.latestReceipt?.pixel == 42)
    #expect(capture.startCount == 1)
    #expect(host.state == .direct)
    await signaling.shutdown(engine: host)
}

@Test @MainActor func hostReportsTheSelectedICEPathAndPreservesTheDisconnectReason() async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let reportPath = try #require(peer.onPathChange)

    #expect(host.state.label == "连接中")
    peer.onInput?(.opened)
    await peer.selectICEPair(.host, .host)
    #expect(host.state.label == "直连")
    await peer.selectICEPair(.relay, .host)
    #expect(host.state.label == "中继")
    #expect(host.state.active)
    await peer.simulateICEInterruption()
    #expect(host.state.label == "中继")
    peer.selectedPair = nil
    await peer.simulateICEInterruption()
    #expect(host.state.label == "连接中")
    #expect(host.state.active)
    await peer.selectICEPair(.host, .serverReflexive)
    #expect(host.state.label == "直连")
    await peer.selectICEPair(.host, .relay)
    #expect(host.state.label == "中继")

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    await reportPath(PeerPath(localCandidateType: .host, remoteCandidateType: .host))
    await reportPath(.failed)
    #expect(host.state.label == "控制端断开了会话")
    #expect(peer.closed)
    await host.close()
}

@Test @MainActor func hostShowsRelayWhenWebRTCUpdatesASelectedPeerReflexiveCandidateInPlace() async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    let servers = [ICEServer(urls: ["turn:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: servers)))
    try await host.receive(SignalingMessage(.answer(sessionID: "s", sdp: "remote-answer")))

    peer.onInput?(.opened)
    await peer.selectICEPair(.host, .peerReflexive)
    #expect(host.state.label == "直连")

    peer.selectedPairAfterRemoteCandidate = .init(
        localType: .host, remoteType: .relay, roundTripTimeSeconds: nil
    )
    let relay = ICECandidate(candidate: "candidate:1 1 udp 123 192.0.2.1 50000 typ relay", sdpMid: "0", sdpMLineIndex: 0)
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "s", candidate: relay)))
    try await waitFor { peer.appliedCandidates == [relay] }
    try #require(peer.appliedCandidates == [relay])
    #expect(host.state.label == "中继")
    await host.close()
}

@Test(arguments: [false, true])
@MainActor func hostShowsTheCurrentPathWhenAnOlderRelayReportArrives(relaySelected: Bool) async throws {
    let peer = OfferPeer()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { _ in })
    let servers = [ICEServer(urls: ["turn:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: servers)))
    try await host.receive(SignalingMessage(.answer(sessionID: "s", sdp: "remote-answer")))
    peer.onInput?(.opened)
    await peer.selectICEPair(.host, .relay)
    let oldPair = peer.selectedPair
    let currentPair = PeerStatistics.CandidatePair(
        localType: .host, remoteType: relaySelected ? .relay : .host, roundTripTimeSeconds: nil
    )
    peer.selectedPairAfterRemoteCandidate = currentPair
    peer.onReadSelectedPair = { [weak peer] in
        guard let peer else { return nil }
        peer.onReadSelectedPair = nil
        await peer.selectICEPair(.host, .host)
        peer.selectedPair = currentPair
        return oldPair
    }
    let relay = ICECandidate(candidate: "candidate:1 1 udp 123 192.0.2.1 50000 typ relay", sdpMid: "0", sdpMLineIndex: 0)
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "s", candidate: relay)))

    try await waitFor { peer.appliedCandidates == [relay] }
    try #require(peer.appliedCandidates == [relay])
    #expect(host.state.label == (relaySelected ? "中继" : "直连"))
    await host.close()
}

@Test(arguments: [
    SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 1600, height: 900)
    ),
    SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 400, height: 225), pixelSize: CGSize(width: 800, height: 450)
    ),
    SharedDisplayConfiguration(
        id: 2, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    ),
])
@MainActor func changingSharedDisplayConfigurationKeepsTheSessionOnTheNewConfiguration(
    newMainDisplay: SharedDisplayConfiguration
) async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 sleepWhileDisplaySwitches: { _ in }, makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    await peer.onPathChange?(.direct)
    peer.onInput?(.opened)

    let reportChange = try #require(capture.onDisplayConfigurationChange)
    capture.mainDisplay = newMainDisplay
    reportChange()
    try await waitFor { capture.startCount == 2 && capture.sink != nil && !host.isSwitchingDisplay }

    #expect(host.state == .direct)
    #expect(!peer.closed)
    #expect(capture.startedDisplayIDs == [1, newMainDisplay.id])
    #expect(capture.outputSize == newMainDisplay.pixelSize)
    try capture.expectFrameDelivered(to: peer.video)
    let change: HostDisplayChange = newMainDisplay.id == 1 ? .resolution : .display
    #expect(peer.captureStatuses == [
        HostCaptureStatus(interruption: nil, displayChange: change), HostCaptureStatus(interruption: nil),
    ])
    #expect(sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await host.close()
}

@Test @MainActor func addingSecondaryDisplayKeepsHostSession() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    await peer.onPathChange?(.direct)
    peer.onInput?(.opened)

    // macOS reports a configuration change while the main display stays the same.
    let reportChange = try #require(capture.onDisplayConfigurationChange)
    reportChange()

    #expect(host.state == .direct)
    #expect(!peer.closed)
    try capture.expectFrameDelivered(to: peer.video)
    #expect(sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await host.close()
}

@Test @MainActor func sharedDisplayRemovalDuringCaptureStartupUsesDisplayChangeReason() async throws {
    let capture = Capture()
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    capture.begin = { [weak capture] in
        capture?.mainDisplay = nil
        // Capture can fail before AppKit delivers its configuration notification.
        throw DisplayCaptureError.mainDisplayUnavailable
    }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(),
                                 makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    await host.close()

    #expect(host.state == .disconnected(.sharedDisplayChanged))
    #expect(peer.closed)
    #expect(sent == [SignalingMessage(.sessionEnded(sessionID: "s", reason: .sharedDisplayChanged))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func displayChangeReleasesHeldInputAndContinuesOnTheNewMainDisplay() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var posted: [PostedMouseEvent] = []
    var rejectFirstRelease = true
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), inject: { event in
        posted.append(event)
        if event.kind == .up(.left), rejectFirstRelease {
            rejectFirstRelease = false
            return false
        }
        return true
    }, makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    await peer.onPathChange?(.direct)
    let reportChange = try #require(capture.onDisplayConfigurationChange)
    let sendInput = try #require(peer.onInput)
    sendInput(.opened)
    sendInput(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    var echoes = peer.echoes.stream.makeAsyncIterator()
    #expect(await echoes.next() == InputMessage(1, .echo))

    capture.mainDisplay = SharedDisplayConfiguration(
        id: 2, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    )
    reportChange()
    reportChange()
    // The release macOS rejected is retried in the background, so the button does not stay down.
    try await waitFor { posted.count == 3 && capture.sink != nil }

    let point = CGPoint(x: 399, y: 499)
    let release = PostedMouseEvent(kind: .up(.left), point: point, clickCount: 1)
    #expect(posted == [PostedMouseEvent(kind: .down(.left), point: point, clickCount: 1), release, release])
    #expect(host.state == .direct)
    #expect(capture.startedDisplayIDs == [1, 2])
    try capture.expectFrameDelivered(to: peer.video)
    #expect(!sent.contains { $0.kind == .sessionEnded })
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsOfferBeforeBufferedLocalCandidate() async throws {
    let candidate = ICECandidate(candidate: "local", sdpMid: "0", sdpMLineIndex: 0)
    let peer = OfferPeer(localCandidates: AsyncStream { output in
        output.yield(candidate)
        output.finish()
    })
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { message in
        messages.continuation.yield(message)
    })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer")))
    #expect(await sent.next() == SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostAppliesOnlyNewerHoverIndependentlyOfReliableInput() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let center = CGPoint(x: 0.5, y: 0.5)
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        guard event.point != CGPoint(x: 399, y: 499) else { return false }
        posted.append(event)
        return true
    }, injectKey: { _ in true }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let input = try #require(peer.onInput)
    let pointer = try #require(peer.onPointer)

    pointer(.message(InputMessage(2, hoverAt: center, modifierFlags: .maskShift)))
    pointer(.message(InputMessage(1, hoverAt: .zero, modifierFlags: [])))
    pointer(.message(InputMessage(2, hoverAt: .zero, modifierFlags: [])))
    pointer(.message(InputMessage(6, hoverAt: CGPoint(x: 1, y: 1), modifierFlags: [])))
    pointer(.message(InputMessage(5, .move(.zero))))

    input(.message(InputMessage(1, .keyDown("KeyA"))))
    input(.message(InputMessage(2, .down(.left, 1, .zero))))
    input(.message(InputMessage(70, .up(.left, 1, center))))
    #expect(await echoIDs(through: 70, from: peer.echoes.stream) == [1, 2, 70])
    pointer(.message(InputMessage(3, hoverAt: .zero, modifierFlags: [])))

    #expect(posted == [
        PostedMouseEvent(kind: .move, point: CGPoint(x: 0, y: 275), flags: .maskShift),
        PostedMouseEvent(kind: .down(.left), point: CGPoint(x: -400, y: 50), clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: CGPoint(x: 0, y: 275), clickCount: 1),
        PostedMouseEvent(kind: .move, point: CGPoint(x: -400, y: 50)),
    ])
    await host.close()
    #expect(peer.onInput == nil)
    #expect(peer.onPointer == nil)
    pointer(.message(InputMessage(7, hoverAt: center, modifierFlags: [])))
    #expect(posted.count == 4)
}

@Test(.timeLimit(.minutes(1)), arguments: MouseButton.allCases)
@MainActor func hostDiscardsLateHoverWhileAMouseButtonIsHeld(button: MouseButton) async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let input = try #require(peer.onInput)
    let pointer = try #require(peer.onPointer)
    let hover = InputMessage(1, hoverAt: CGPoint(x: 0.5, y: 0.5), modifierFlags: [])
    let downPoint = CGPoint(x: -400, y: 50)
    let hoverPoint = CGPoint(x: 0, y: 275)

    input(.message(InputMessage(2, .down(button, 1, .zero))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [2])
    pointer(.message(hover))
    input(.message(InputMessage(3, .releaseAll)))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [3])

    let expected = [
        PostedMouseEvent(kind: .down(button), point: downPoint, clickCount: 1),
        PostedMouseEvent(kind: .up(button), point: downPoint, clickCount: 1),
    ]
    #expect(posted == expected)

    pointer(.message(InputMessage(2, hoverAt: CGPoint(x: 0.5, y: 0.5), modifierFlags: [])))
    #expect(posted == expected + [PostedMouseEvent(kind: .move, point: hoverPoint)])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostPostsSharedDisplayMouseEventsAndEchoesTheirIDs() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try #require(peer.onInput != nil)

    let center = CGPoint(x: 0.5, y: 0.5)
    let actions: [InputMessage.Action] = [
        .move(.zero), .down(.left, 2, center), .move(CGPoint(x: 1, y: 1)),
        .up(.left, 2, center), .down(.right, 1, center), .down(.left, 1, center), .releaseAll,
    ]
    var echoes = peer.echoes.stream.makeAsyncIterator()
    for (index, action) in actions.enumerated() {
        let id = UInt64(index + 1)
        peer.onInput?(.message(InputMessage(id, action)))
        #expect(await echoes.next() == InputMessage(id, .echo))
    }

    let centerOnDisplay = CGPoint(x: 0, y: 275)
    #expect(posted == [
        PostedMouseEvent(kind: .move, point: CGPoint(x: -400, y: 50)),
        PostedMouseEvent(kind: .down(.left), point: centerOnDisplay, clickCount: 2),
        PostedMouseEvent(kind: .drag(.left), point: CGPoint(x: 399, y: 499), clickCount: 2),
        PostedMouseEvent(kind: .up(.left), point: centerOnDisplay, clickCount: 2),
        PostedMouseEvent(kind: .down(.right), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .down(.left), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.right), point: centerOnDisplay, clickCount: 1),
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostDragsAndReleasesMiddleAndSideButtonsWhenTheSessionEnds() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let center = CGPoint(x: 0.5, y: 0.5)
    deliver(.message(InputMessage(1, .down(.middle, 1, center))))
    deliver(.message(InputMessage(2, .move(CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(3, .up(.middle, 1, center))))
    deliver(.message(InputMessage(4, .down(.back, 1, center))))
    deliver(.message(InputMessage(5, .down(.forward, 1, center))))
    #expect(await echoIDs(through: 5, from: peer.echoes.stream) == [1, 2, 3, 4, 5])

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    try await waitFor { posted.count == 7 }
    let centerOnDisplay = CGPoint(x: 0, y: 275)
    let corner = CGPoint(x: 399, y: 499)
    #expect(posted == [
        PostedMouseEvent(kind: .down(.middle), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .drag(.middle), point: corner, clickCount: 1),
        PostedMouseEvent(kind: .up(.middle), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .down(.back), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .down(.forward), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.forward), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.back), point: centerOnDisplay, clickCount: 1),
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [
    ([MouseButton.left, .back], MouseButton.left),
    ([.back, .left], .left),
    ([.middle, .right], .right),
    ([.right, .left], .left),
    ([.middle, .forward], .forward),
])
@MainActor func dragWithSeveralButtonsHeldPrefersLeftThenRight(held: [MouseButton], dragged: MouseButton) async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    for (index, button) in held.enumerated() {
        deliver(.message(InputMessage(UInt64(index + 1), .down(button, 1, CGPoint(x: 0.5, y: 0.5)))))
    }
    let moveID = UInt64(held.count + 1)
    deliver(.message(InputMessage(moveID, .move(CGPoint(x: 1, y: 1)))))
    #expect(await echoIDs(through: moveID, from: peer.echoes.stream).last == moveID)
    #expect(posted.last?.kind == .drag(dragged))
    await host.close()
}

@Test(arguments: MouseButton.allCases)
func quartzMouseEventsCarryTheirButtonNumber(button: MouseButton) throws {
    let point = CGPoint(x: 12, y: 34)
    let (down, up, drag): (CGEventType, CGEventType, CGEventType) = switch button {
    case .left: (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
    case .right: (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
    case .middle, .back, .forward: (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
    }
    for (kind, type) in [(PostedMouseEvent.Kind.down(button), down), (.up(button), up), (.drag(button), drag)] {
        let event = try #require(QuartzInputInjector.makeEvent(
            PostedMouseEvent(kind: kind, point: point, clickCount: 2, flags: .maskShift)))
        #expect(event.type == type)
        #expect(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(button.buttonNumber))
        #expect(event.getIntegerValueField(.mouseEventClickState) == 2)
        #expect(event.location == point)
        #expect(event.flags.contains(.maskShift))
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostPostsPixelScrollEventsWithTheirPhases() async throws {
    let peer = OfferPeer()
    var posted: [PostedScrollEvent] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        injectScroll: { event in
            posted.append(event)
            return true
        }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let scrolls = [
        ScrollInput(deltaX: 0.375, deltaY: -6.25, scrollPhase: 2),
        ScrollInput(deltaX: 0, deltaY: -3.125, momentumPhase: 2),
        ScrollInput(deltaX: 0, deltaY: 0, momentumPhase: 3),
        ScrollInput(deltaX: -20, deltaY: 24),
    ]

    for (index, scroll) in scrolls.enumerated() {
        let point = index == scrolls.count - 1 ? CGPoint(x: 1, y: 1) : CGPoint(x: 0.5, y: 0.5)
        deliver(.message(InputMessage(UInt64(index + 1), .scroll(scroll, at: point))))
    }
    #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [1, 2, 3, 4])
    #expect(posted.map(\.unit) == [.pixel, .pixel, .pixel, .pixel])
    #expect(posted.map(\.deltaX) == [0, 0, 0, -20])
    #expect(posted.map(\.deltaY) == [-6, -3, 0, 24])
    #expect(posted.map(\.scrollPhase) == [2, nil, nil, nil])
    #expect(posted.map(\.momentumPhase) == [nil, 2, 3, nil])
    let center = CGPoint(x: 0, y: 275)
    #expect(posted.map(\.location) == [center, center, center, CGPoint(x: 399, y: 499)])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostScrollCarriesFractionalPixelsAcrossEvents() async throws {
    let peer = OfferPeer()
    var posted: [PostedScrollEvent] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        injectScroll: { event in
            if event.momentumPhase == 2 { return false }
            posted.append(event)
            return true
        }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let changed = ScrollInput(deltaX: 0.375, deltaY: -0.375, scrollPhase: 2)

    deliver(.message(InputMessage(1, .scroll(changed))))
    deliver(.message(InputMessage(2, .scroll(ScrollInput(deltaX: 0.375, deltaY: -0.375, momentumPhase: 2)))))
    deliver(.message(InputMessage(3, .scroll(changed))))
    deliver(.message(InputMessage(3, .scroll(changed))))
    deliver(.message(InputMessage(4, .scroll(changed))))
    deliver(.message(InputMessage(5, .scroll(ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 4)))))

    #expect(await echoIDs(through: 5, from: peer.echoes.stream) == [1, 3, 4, 5])
    deliver(.message(InputMessage(6, .scroll(changed))))
    deliver(.closed)
    deliver(.message(InputMessage(7, .scroll(changed))))
    await host.close()
    #expect(posted.map(\.deltaX) == [0, 1, 0, 0])
    #expect(posted.map(\.deltaY) == [0, -1, 0, 0])
    #expect(posted.map(\.scrollPhase) == [2, 2, 2, 4])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostKeepsFractionalPixelsWithinTheirGesture() async throws {
    let peer = OfferPeer()
    var posted: [PostedScrollEvent] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        injectScroll: { event in
            posted.append(event)
            return true
        }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let scrolls = [
        ScrollInput(deltaX: 0.5, deltaY: 0, scrollPhase: 2),
        ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 4),
        ScrollInput(deltaX: 3, deltaY: 0),
        ScrollInput(deltaX: 0.25, deltaY: 0, momentumPhase: 1),
        ScrollInput(deltaX: 0, deltaY: 0, momentumPhase: 3),
        ScrollInput(deltaX: 0.75, deltaY: 0, momentumPhase: 1),
        ScrollInput(deltaX: 0.5, deltaY: 0, scrollPhase: 1),
        ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 8),
        ScrollInput(deltaX: 0.25, deltaY: 0, scrollPhase: 2),
        ScrollInput(deltaX: 0.5, deltaY: 0, scrollPhase: 1),
        ScrollInput(deltaX: 0, deltaY: 0, scrollPhase: 4),
        ScrollInput(deltaX: 0.25, deltaY: 0, scrollPhase: 1),
    ]
    for (index, scroll) in scrolls.enumerated() {
        deliver(.message(InputMessage(UInt64(index + 1), .scroll(scroll))))
    }
    #expect(await echoIDs(through: 12, from: peer.echoes.stream) == Array(1...12))
    #expect(posted.map(\.deltaX) == [0, 0, 3, 1, 0, 1, 0, 0, 0, 0, 0, 0])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostRetainsTheOldDragLocationUntilReleaseRecovers() async throws {
    let first = OfferPeer()
    let second = OfferPeer()
    var peers = [first, second]
    @MainActor final class ReleasePermission {
        var granted = false
    }
    let releasePermission = ReleasePermission()
    var released: [CGPoint] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        inject: { event in
            guard case .up = event.kind else { return true }
            guard releasePermission.granted else { return false }
            released.append(event.point)
            return true
        }, makePeer: { _, _ in peers.removeFirst() }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(first.onInput)
    deliver(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 0.75, y: 0.5)))))
    #expect(await echoIDs(through: 1, from: first.echoes.stream) == [1])
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))

    releasePermission.granted = true
    second.onInput?(.message(InputMessage(1, .releaseAll)))
    #expect(await echoIDs(through: 1, from: second.echoes.stream) == [1])
    #expect(released == [CGPoint(x: 200, y: 275)])
    await host.close()
}

private enum ReleaseTrigger: CaseIterable {
    case releaseAll
    case channelClose
    case sessionEnd
}

@Test(.timeLimit(.minutes(1)), arguments: ReleaseTrigger.allCases)
@MainActor private func hostReleasesKeysAndModifiersWhenInputEnds(trigger: ReleaseTrigger) async throws {
    let peer = OfferPeer()
    let release = AsyncStream.makeStream(of: Void.self)
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        posted.append(event)
        if event.virtualKey == 0x37, !event.isDown { release.continuation.yield() }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("MetaLeft"))))
    deliver(.message(InputMessage(2, .keyDown("ShiftRight"))))
    deliver(.message(InputMessage(3, .keyDown("ArrowLeft"))))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [1, 2, 3])

    switch trigger {
    case .releaseAll:
        deliver(.message(InputMessage(4, .releaseAll)))
        #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [4])
    case .channelClose:
        deliver(.closed)
        deliver(.message(InputMessage(4, .keyDown("KeyA"))))
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var releases = release.stream.makeAsyncIterator()
                return await releases.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        #expect(completed)
    case .sessionEnd:
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
        try await waitFor { posted.count == 6 }
    }

    #expect(posted.map(\.virtualKey) == [0x37, 0x3C, 0x7B, 0x7B, 0x3C, 0x37])
    #expect(posted.map(\.isDown) == [true, true, true, false, false, false])
    let shortcutFlags: CGEventFlags = [.maskCommand, .maskShift]
    #expect(posted.map { $0.flags.intersection(shortcutFlags) } == [
        .maskCommand, shortcutFlags, shortcutFlags, shortcutFlags, .maskCommand, [],
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedPathReleasesMixedInputBeforeTheNextSession() async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    var mouse: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: {
        mouse.append($0)
        return true
    }, injectKey: keyboard.post, makePeer: { _, _ in peer }, send: { _ in })

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("MetaLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])
    let reportPath = try #require(peer.onPathChange)
    await reportPath(.failed)
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(keyboard.posted.map(\.isDown) == [true, false])
    #expect(mouse.map(\.kind) == [.down(.left), .up(.left)])

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    deliver(.message(InputMessage(3, .keyDown("MetaLeft"))))
    peer.onInput?(.message(InputMessage(1, .move(.zero))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    #expect(mouse.last?.kind == .move)
    #expect(mouse.last?.flags.contains(.maskCommand) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostReleasesKeysFromThePreviousSessionWhenInjectionRecovers(waitWhileIdle: Bool) async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: keyboard.post,
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("MetaLeft"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    keyboard.permitted = false
    await host.close()
    #expect(keyboard.posted.map(\.isDown) == [true])
    keyboard.permitted = true

    if waitWhileIdle {
        let released = keyboard.released.stream
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var releases = released.makeAsyncIterator()
                return await releases.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        #expect(completed)
    }

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    #expect(keyboard.posted.map(\.virtualKey) == [0x37, 0x37, 0x00])
    #expect(keyboard.posted.map(\.isDown) == [true, false, true])
    #expect(keyboard.posted.last?.flags.contains(.maskCommand) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostIgnoresUnpairedAndDuplicateKeysAndPreservesModifierSides() async throws {
    let peer = OfferPeer()
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let inputs: [InputMessage] = [
        InputMessage(1, .keyUp("MetaLeft")),
        InputMessage(2, .keyDown("Unidentified")),
        InputMessage(3, .keyDown("MetaRight", repeatKey: true)),
        InputMessage(4, .keyDown("MetaLeft")),
        InputMessage(4, .keyDown("KeyA")),
        InputMessage(5, .keyDown("MetaRight")),
        InputMessage(6, .keyUp("MetaLeft")),
        InputMessage(7, .keyDown("KeyA")),
        InputMessage(8, .keyUp("MetaRight")),
        InputMessage(9, .keyUp("KeyA")),
    ]
    for message in inputs { deliver(.message(message)) }
    #expect(await echoIDs(through: 9, from: peer.echoes.stream) == [4, 5, 6, 7, 8, 9])
    #expect(posted.map(\.virtualKey) == [0x37, 0x36, 0x37, 0x00, 0x36, 0x00])
    #expect(posted.map { $0.flags.contains(.maskCommand) } == [true, true, true, true, false, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostInjectsMediaKeysAndReleasesThemWithOtherKeys() async throws {
    let peer = OfferPeer()
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("F8"))))
    peer.onInput?(.message(InputMessage(2, .keyDown("MediaPlayPause"))))
    peer.onInput?(.message(InputMessage(3, .keyDown("AudioVolumeUp"))))
    peer.onInput?(.message(InputMessage(4, .keyDown("AudioVolumeUp", repeatKey: true))))
    peer.onInput?(.message(InputMessage(5, .releaseAll)))
    #expect(await echoIDs(through: 5, from: peer.echoes.stream) == [1, 2, 3, 4, 5])

    #expect(posted.map(\.code) == [
        "F8", "MediaPlayPause", "AudioVolumeUp", "AudioVolumeUp", "AudioVolumeUp", "MediaPlayPause", "F8",
    ])
    #expect(posted.map(\.virtualKey) == [0x64, nil, 0x48, 0x48, 0x48, nil, 0x64])
    #expect(posted.map(\.auxiliaryKey) == [nil, 16, 0, 0, 0, 16, nil])
    #expect(posted.map(\.isDown) == [true, true, true, true, false, false, false])
    #expect(posted.map(\.isRepeat) == [false, false, false, true, false, false, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedKeyUpDoesNotModifyLaterInput() async throws {
    let peer = OfferPeer()
    var rejectControlUpOnce = true
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        if event.virtualKey == 0x3B, !event.isDown, rejectControlUpOnce {
            rejectControlUpOnce = false
            return false
        }
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("ControlLeft"))))
    peer.onInput?(.message(InputMessage(2, .keyUp("ControlLeft"))))
    peer.onInput?(.message(InputMessage(3, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream).last == 3)
    #expect(posted.map(\.virtualKey) == [0x3B, 0x3B, 0x00])
    #expect(posted.last?.flags.contains(.maskControl) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostInjectsAndReleasesUnidentifiedKeysByTheirNativeIdentity() async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: keyboard.post,
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let auxiliary = PhysicalKey(macOSKey: .init(.auxiliary, 23))
    let virtual = PhysicalKey(macOSKey: .init(.virtual, 200))
    peer.onInput?(.message(InputMessage(1, .keyDown(auxiliary))))
    peer.onInput?(.message(InputMessage(2, .keyDown(virtual))))
    peer.onInput?(.message(InputMessage(3, .keyUp(auxiliary))))
    peer.onInput?(.message(InputMessage(4, .releaseAll)))
    #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [1, 2, 3, 4])
    #expect(keyboard.posted.map(\.auxiliaryKey) == [23, nil, 23, nil])
    #expect(keyboard.posted.map(\.virtualKey) == [nil, 200, nil, 200])
    #expect(keyboard.posted.map(\.isDown) == [true, true, false, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: ReleaseTrigger.allCases)
@MainActor private func hostRetriesRejectedReleaseWithoutMoreInput(trigger: ReleaseTrigger) async throws {
    let peer = OfferPeer()
    let recovered = AsyncStream.makeStream(of: Void.self)
    var attempted: [PostedMouseEvent.Kind] = []
    var rejectRightUp = true
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        attempted.append(event.kind)
        if event.kind == .up(.right) {
            if rejectRightUp {
                rejectRightUp = false
                return false
            }
            recovered.continuation.yield()
        }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    var echoes = peer.echoes.stream.makeAsyncIterator()
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(2, .down(.right, 2, .zero))))
    #expect(await echoes.next() == InputMessage(1, .echo))
    #expect(await echoes.next() == InputMessage(2, .echo))

    switch trigger {
    case .releaseAll:
        deliver(.message(InputMessage(3, .releaseAll)))
    case .channelClose:
        deliver(.closed)
        deliver(.message(InputMessage(3, .move(.zero))))
    case .sessionEnd:
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    }

    let recoveredInTime = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            var posted = recovered.stream.makeAsyncIterator()
            return await posted.next() != nil
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(2))
            return false
        }
        defer { group.cancelAll() }
        return await group.next() ?? false
    }
    #expect(recoveredInTime)
    if trigger == .releaseAll, recoveredInTime {
        #expect(await echoes.next() == InputMessage(3, .echo))
    }
    #expect(attempted == [.down(.left), .down(.right), .up(.right), .up(.left), .up(.right)])
    await host.close()

    if trigger == .channelClose {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
        deliver(.message(InputMessage(4, .down(.right, 1, .zero))))
        peer.onInput?(.message(InputMessage(1, .move(.zero))))
        #expect(await echoes.next() == InputMessage(1, .echo))
        #expect(attempted.last == .move)
        await host.close()
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostEchoesAKeyUpAfterBackgroundInjection() async throws {
    @MainActor final class ReleaseGate {
        var isBlocked = true
    }
    let peer = OfferPeer()
    let releaseGate = ReleaseGate()
    var releasedKeys: [String] = []
    var observedEchoes: [UInt64] = []
    peer.acceptsEcho = {
        if $0.eventID == 3 { #expect(releasedKeys.contains("KeyA")) }
        observedEchoes.append($0.eventID)
        return true
    }
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        if !event.isDown {
            if event.code == "KeyA", releaseGate.isBlocked { return false }
            releasedKeys.append(event.code)
        }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("KeyA"))))
    deliver(.message(InputMessage(2, .keyDown("KeyB"))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])

    let release = InputMessage(3, .keyUp("KeyA"))
    deliver(.message(release))
    // Only the background cleanup can release the other held key.
    try await waitFor { releasedKeys.contains("KeyB") }
    try #require(releasedKeys == ["KeyB"])
    #expect(observedEchoes == [1, 2])
    releaseGate.isBlocked = false
    try await waitFor { releasedKeys.contains("KeyA") }
    #expect(releasedKeys == ["KeyB", "KeyA"])
    try #require(observedEchoes == [1, 2, 3])

    deliver(.message(release))
    deliver(.message(InputMessage(4, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [3, 4])
    #expect(observedEchoes == [1, 2, 3, 4])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostEchoesDelayedReleaseAllInOrderAfterEveryInjection() async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [.left])
    let releaseAttempts = ReleaseAttempts()
    var echoAttempts: [UInt64] = []
    peer.acceptsEcho = {
        if $0.eventID == 3 || $0.eventID == 4 {
            #expect(keyboard.posted.map(\.isDown) == [true, false])
            #expect(mouse.posted.contains { $0.kind == .up(.left) })
        }
        echoAttempts.append($0.eventID)
        return true
    }
    peer.rejectEchoOnce = 3
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        let posted = mouse.post(event)
        if !posted { releaseAttempts.record() }
        return posted
    }, injectKey: keyboard.post, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])

    deliver(.message(InputMessage(3, .releaseAll)))
    deliver(.message(InputMessage(4, .releaseAll)))
    try await waitFor { releaseAttempts.sawBackgroundRetry }
    try #require(releaseAttempts.sawBackgroundRetry)
    #expect(!peer.closed)
    #expect(echoAttempts == [1, 2])
    #expect(keyboard.posted.map(\.isDown) == [true, false])
    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.count == 2 }
    try #require(mouse.posted.map(\.kind) == [.down(.left), .up(.left)])

    deliver(.message(InputMessage(5, .move(.zero))))
    #expect(await echoIDs(through: 5, from: peer.echoes.stream) == [3, 4, 5])
    #expect(echoAttempts == [1, 2, 3, 3, 4, 5])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostBoundsDeferredReleaseEchoes(closesBeforeRecovery: Bool) async throws {
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    var peers = [peer, nextPeer]
    let keyboard = RecordingKeyboardInjector()
    let capture = Capture()
    var resumeBackgroundRetry: AsyncStream<Void>.Continuation?
    defer {
        keyboard.permitted = true
        resumeBackgroundRetry?.finish()
    }
    var echoedIDs: [UInt64] = []
    var rejectedIDs: [UInt64] = []
    peer.acceptsEcho = {
        if $0.action == .echo { echoedIDs.append($0.eventID) }
        if $0.action == .notExecuted { rejectedIDs.append($0.eventID) }
        return true
    }
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture,
        access: grantedHostPermissions(), injectKey: keyboard.post,
        sleepBeforeReleaseRetry: { phase, _ in
            guard !Task.isCancelled else { return }
            switch phase {
            case .short:
                // A new short retry cancels the previous background retry.
                resumeBackgroundRetry = nil
            case .background:
                // A failed recovery must suspend again so the assertion can time out.
                let (wakeups, resume) = AsyncStream<Void>.makeStream()
                resumeBackgroundRetry = resume
                var wakeup = wakeups.makeAsyncIterator()
                _ = await wakeup.next()
            }
        }, makePeer: { _, _ in peers.removeFirst() }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    try #require(await echoIDs(through: 1, from: peer.echoes.stream) == [1])

    keyboard.permitted = false
    // The rejected key-down confirms that every release in its batch has been processed.
    for batch in [UInt64(2)...9, UInt64(11)...262] {
        for id in batch {
            deliver(.message(InputMessage(id, .releaseAll)))
        }
        let nextID = batch.upperBound + 1
        deliver(.message(InputMessage(nextID, .keyDown("KeyB"))))
        try await waitFor { rejectedIDs.contains(nextID) || peer.closed }
        try #require(rejectedIDs.contains(nextID))
    }
    try #require(!peer.closed)
    #expect(echoedIDs == [1])
    #expect(keyboard.posted.map(\.isDown) == [true])

    if closesBeforeRecovery {
        deliver(.closed)
        try #require(peer.onInput == nil)
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
        try #require(keyboard.posted.map(\.isDown) == [true])
    }
    try await waitFor { resumeBackgroundRetry != nil }
    let resume = try #require(resumeBackgroundRetry)
    keyboard.permitted = true
    resume.yield()
    try await waitFor { keyboard.posted.last?.isDown == false }
    try #require(keyboard.posted.map(\.isDown) == [true, false])

    if closesBeforeRecovery {
        #expect(echoedIDs == [1])
        let deliverNext = try #require(nextPeer.onInput)
        deliverNext(.message(InputMessage(1, .keyDown("KeyA"))))
        #expect(await echoIDs(through: 1, from: nextPeer.echoes.stream) == [1])
        #expect(keyboard.posted.last?.flags.contains(.maskShift) == false)
    } else {
        // The oldest four IDs were evicted. Recovery sends the remaining original IDs in order.
        #expect(echoedIDs.count == 257)
        #expect(echoedIDs.first == 1)
        #expect(echoedIDs.dropFirst().elementsEqual([6, 7, 8, 9] + Array(11...262)))
        #expect(!peer.closed)
    }
    #expect(rejectedIDs == [10, 263])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func hostDiscardsReleaseEchoesOnChannelClose(releaseAll: Bool, closesDuringShortRetry: Bool) async throws {
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let releaseAttempts = ReleaseAttempts()
    var closeOnRejectedRelease: (() -> Void)?
    var oldEchoes: [UInt64] = []
    var newEchoes: [UInt64] = []
    peer.acceptsEcho = {
        oldEchoes.append($0.eventID)
        return true
    }
    nextPeer.acceptsEcho = {
        newEchoes.append($0.eventID)
        return true
    }
    var peers = [peer, nextPeer]
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), injectKey: { event in
        let posted = keyboard.post(event)
        if !posted && !event.isDown {
            releaseAttempts.record()
            closeOnRejectedRelease?()
            closeOnRejectedRelease = nil
        }
        return posted
    }, makePeer: { _, _ in peers.removeFirst() }, send: { _ in })

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    keyboard.permitted = false
    if closesDuringShortRetry { closeOnRejectedRelease = { deliver(.closed) } }
    deliver(.message(InputMessage(2, releaseAll ? .releaseAll : .keyUp("ShiftLeft"))))
    if closesDuringShortRetry {
        try await waitFor { peer.onInput == nil }
        try #require(peer.onInput == nil)
    } else {
        try await waitFor { releaseAttempts.sawBackgroundRetry }
        try #require(releaseAttempts.sawBackgroundRetry)
        deliver(.closed)
    }
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    let deliverNext = try #require(nextPeer.onInput)
    #expect(keyboard.posted.map(\.isDown) == [true])

    keyboard.permitted = true
    try await waitFor { keyboard.posted.count >= 2 }
    try #require(keyboard.posted.map(\.code) == ["ShiftLeft", "ShiftLeft"])
    #expect(keyboard.posted.map(\.isDown) == [true, false])
    #expect(oldEchoes == [1])
    #expect(newEchoes.isEmpty)

    deliverNext(.message(InputMessage(1, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 1, from: nextPeer.echoes.stream) == [1])
    #expect(newEchoes == [1])
    #expect(keyboard.posted.last?.flags.contains(.maskShift) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: MouseButton.allCases)
@MainActor func hostRecoversARejectedMouseUpWithoutMoreInput(button: MouseButton) async throws {
    let peer = OfferPeer()
    let mouse = RecordingMouseInjector(blockedReleases: [button])
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: mouse.post,
                                 injectKey: keyboard.post, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let edge = CGPoint(x: 1, y: 1)
    deliver(.message(InputMessage(1, .down(button, 2, edge))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])

    deliver(.message(InputMessage(2, .up(button, 2, edge))))
    deliver(.message(InputMessage(3, .keyDown("KeyA"))))
    // An unrelated key can complete while the original mouse-up is still pending.
    var replies = peer.echoes.stream.makeAsyncIterator()
    try #require(await replies.next() == InputMessage(3, .echo))
    try #require(mouse.posted.map(\.kind) == [.down(button)])
    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.contains { $0.kind == .up(button) } }
    #expect(mouse.posted == [
        PostedMouseEvent(kind: .down(button), point: CGPoint(x: 399, y: 499), clickCount: 2),
        PostedMouseEvent(kind: .up(button), point: CGPoint(x: 399, y: 499), clickCount: 2),
    ])

    deliver(.message(InputMessage(4, .move(.zero))))
    #expect(await echoIDs(through: 4, from: peer.echoes.stream).last == 4)
    #expect(mouse.posted.last == PostedMouseEvent(kind: .move, point: CGPoint(x: -400, y: 50)))
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostReportsMouseUpAbandonedByReleaseAll() async throws {
    let peer = OfferPeer()
    let mouse = RecordingMouseInjector(blockedReleases: [.left])
    let heldPoint = CGPoint(x: -400, y: 50)
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        if event.kind == .up(.left), event.point == heldPoint { mouse.blockedReleases.removeAll() }
        return mouse.post(event)
    }, injectKey: { _ in true }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    var replies = peer.echoes.stream.makeAsyncIterator()
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    try #require(await replies.next() == InputMessage(1, .echo))

    deliver(.message(InputMessage(2, .up(.left, 2, CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(3, .keyDown("KeyA"))))
    try #require(await replies.next() == InputMessage(3, .echo))
    try #require(mouse.posted.map(\.kind) == [.down(.left)])

    // Release-all uses the last applied position and supersedes the explicit mouse-up.
    deliver(.message(InputMessage(4, .releaseAll)))
    try #require(await replies.next() == InputMessage(2, .notExecuted))
    #expect(await replies.next() == InputMessage(4, .echo))
    #expect(mouse.posted.last == PostedMouseEvent(kind: .up(.left), point: heldPoint, clickCount: 1))
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func delayedMouseUpPreservesItsTargetAndOtherHeldInput() async throws {
    let peer = OfferPeer()
    var results: [InputMessage] = []
    peer.acceptsEcho = {
        results.append($0)
        return true
    }
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [.left])
    var postedScrolls: [PostedScrollEvent] = []
    var releaseLogs: [(level: OSLogType, outcome: String)] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), inject: mouse.post,
        injectKey: keyboard.post, injectScroll: { event in
            postedScrolls.append(event)
            return true
        }, logInjectionResult: { level, eventID, outcome in
            if eventID == 4 { releaseLogs.append((level, outcome)) }
        }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.right, 1, .zero))))
    deliver(.message(InputMessage(3, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [1, 2, 3])

    deliver(.message(InputMessage(4, .up(.left, 2, CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(5, .move(CGPoint(x: 0.5, y: 0.5)))))
    let scroll = ScrollInput(deltaX: -4, deltaY: 8, scrollPhase: CGScrollPhase.changed.rawValue)
    deliver(.message(InputMessage(6, .scroll(scroll, at: CGPoint(x: 0.25, y: 0.5)))))
    deliver(.message(InputMessage(7, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 7, from: peer.echoes.stream) == [5, 6, 7])
    #expect(mouse.posted.map(\.kind) == [.down(.right), .down(.left), .drag(.right)])
    #expect(mouse.posted.last?.point == CGPoint(x: 0, y: 275))
    #expect(mouse.posted.last?.flags.contains(.maskShift) == true)
    let postedScroll = try #require(postedScrolls.first)
    #expect(postedScrolls.count == 1)
    #expect(postedScroll.unit == .pixel)
    #expect(postedScroll.deltaX == -4)
    #expect(postedScroll.deltaY == 8)
    #expect(postedScroll.scrollPhase == CGScrollPhase.changed.rawValue)
    #expect(postedScroll.location == CGPoint(x: -200, y: 275))
    #expect(postedScroll.flags.contains(.maskShift))

    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.contains { $0.kind == .up(.left) } }
    #expect(mouse.posted.map(\.kind) == [.down(.right), .down(.left), .drag(.right), .up(.left)])
    #expect(mouse.posted.last?.point == CGPoint(x: 399, y: 499))
    #expect(mouse.posted.last?.clickCount == 2)
    #expect(mouse.posted.last?.flags.contains(.maskShift) == true)
    #expect(keyboard.posted.map(\.isDown) == [true, true])

    deliver(.message(InputMessage(8, .releaseAll)))
    #expect(await echoIDs(through: 8, from: peer.echoes.stream) == [4, 8])
    #expect(mouse.posted.last == PostedMouseEvent(
        kind: .up(.right), point: CGPoint(x: 0, y: 275), clickCount: 1
    ))
    #expect(keyboard.posted.map(\.isDown) == [true, true, false, false])
    await host.close()
    #expect(results.filter { $0.eventID == 4 } == [InputMessage(4, .echo)])
    #expect(releaseLogs.map(\.outcome) == ["no immediate result", "executed (background)"])
    #expect(releaseLogs.map(\.level) == [.debug, .debug])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func rightClickCompletesWhileLeftReleaseIsBlocked(rightReleaseAlsoFails: Bool) async throws {
    let peer = OfferPeer()
    let mouse = RecordingMouseInjector(blockedReleases: rightReleaseAlsoFails ? [.left, .right] : [.left])
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: mouse.post,
                                 injectKey: keyboard.post, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("KeyA"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])

    deliver(.message(InputMessage(3, .up(.left, 1, CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(4, .up(.left, 1, .zero))))
    deliver(.message(InputMessage(5, .down(.right, 1, .zero))))
    deliver(.message(InputMessage(6, .up(.right, 1, .zero))))
    deliver(.message(InputMessage(7, .keyUp("KeyA"))))
    // The key release confirms both mouse-up messages finished foreground processing.
    let echoes = await echoIDs(through: 7, from: peer.echoes.stream)
    #expect(echoes == (rightReleaseAlsoFails ? [5, 7] : [5, 6, 7]))
    mouse.blockedReleases.remove(.right)
    try await waitFor { mouse.posted.contains { $0.kind == .up(.right) } }
    #expect(mouse.posted.map(\.kind) == [.down(.left), .down(.right), .up(.right)])

    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.count >= 4 }
    #expect(Array(mouse.posted.dropFirst(2)) == [
        PostedMouseEvent(kind: .up(.right), point: CGPoint(x: -400, y: 50), clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: CGPoint(x: 399, y: 499), clickCount: 1),
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostFinishesRejectedMouseReleaseAcrossInputClosure(closesChannel: Bool) async throws {
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [.left])
    let first = SignalingMessage(.sessionStarted(sessionID: "first", iceServers: []))
    let end = SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected))
    let next = SignalingMessage(.sessionStarted(sessionID: "next", iceServers: []))
    var peers = [peer, nextPeer]
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: mouse.post,
                                 injectKey: keyboard.post, makePeer: { _, _ in peers.removeFirst() }, send: { _ in })
    try await host.receive(first)
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])
    deliver(.message(InputMessage(3, .up(.left, 1, CGPoint(x: 0.5, y: 0.5)))))

    // Close the channel during a short retry, or end the session during background retry.
    if closesChannel {
        var rejected = mouse.rejectedRelease.stream.makeAsyncIterator()
        _ = await rejected.next()
        deliver(.closed)
    } else {
        deliver(.message(InputMessage(4, .keyDown("KeyA"))))
        try #require(await echoIDs(through: 4, from: peer.echoes.stream) == [4])
        try await host.receive(end)
        try await host.receive(next)
        #expect(mouse.posted.map(\.kind) == [.down(.left)])
    }
    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.count >= 2 }
    let firstPoint = CGPoint(x: -400, y: 50)
    #expect(mouse.posted.map(\.kind) == [.down(.left), .up(.left)])
    #expect(mouse.posted.first?.flags.contains(.maskShift) == true)
    #expect(mouse.posted.last == PostedMouseEvent(kind: .up(.left), point: firstPoint, clickCount: 1))
    #expect(keyboard.posted.filter { $0.code == "ShiftLeft" }.map(\.isDown) == [true, false])
    if closesChannel {
        try await host.receive(end)
        try await host.receive(next)
    }

    let deliverNext = try #require(nextPeer.onInput)
    let edge = CGPoint(x: 1, y: 1)
    deliverNext(.message(InputMessage(1, .down(.left, 2, edge))))
    deliver(.message(InputMessage(5, .releaseAll)))
    deliverNext(.message(InputMessage(2, .move(CGPoint(x: 0.5, y: 0.5)))))
    deliverNext(.message(InputMessage(3, .releaseAll)))
    #expect(await echoIDs(through: 3, from: nextPeer.echoes.stream) == [1, 2, 3])
    await host.close()
    let nextPoint = CGPoint(x: 0, y: 275)
    #expect(Array(mouse.posted.dropFirst(2)) == [
        PostedMouseEvent(kind: .down(.left), point: CGPoint(x: 399, y: 499), clickCount: 2),
        PostedMouseEvent(kind: .drag(.left), point: nextPoint, clickCount: 2),
        PostedMouseEvent(kind: .up(.left), point: nextPoint, clickCount: 2),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func channelCloseDuringMouseReleaseClearsShiftBeforeRemainingButton() async throws {
    enum Release: Equatable {
        case mouse(MouseButton)
        case shift
    }

    let peer = OfferPeer()
    let mouse = RecordingMouseInjector(blockedReleases: [.left, .right])
    var releases: [Release] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        inject: { event in
            guard mouse.post(event) else { return false }
            if case .up(let button) = event.kind {
                releases.append(.mouse(button))
                if releases.count == 1 { peer.onInput?(.closed) }
            }
            return true
        }, injectKey: { event in
            if event.code == "ShiftLeft", !event.isDown { releases.append(.shift) }
            return true
        }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let edge = CGPoint(x: 1, y: 1)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(3, .down(.right, 1, .zero))))
    deliver(.message(InputMessage(4, .up(.left, 1, edge))))
    deliver(.message(InputMessage(5, .up(.right, 1, .zero))))
    deliver(.message(InputMessage(6, .keyDown("KeyA"))))
    try #require(await echoIDs(through: 6, from: peer.echoes.stream) == [1, 2, 3, 6])
    try #require(releases.isEmpty)
    var lateResults: [InputMessage] = []
    peer.acceptsEcho = {
        lateResults.append($0)
        return true
    }

    mouse.blockedReleases.removeAll()
    try await waitFor { mouse.posted.count == 4 && releases.contains(.shift) }
    #expect(releases == [.mouse(.left), .shift, .mouse(.right)])
    let firstRelease = try #require(mouse.posted.dropFirst(2).first)
    #expect(firstRelease.point == CGPoint(x: 399, y: 499))
    #expect(firstRelease.flags.contains(.maskShift))
    #expect(mouse.posted.last == PostedMouseEvent(
        kind: .up(.right), point: CGPoint(x: 399, y: 499), clickCount: 1
    ))
    await host.close()
    #expect(lateResults.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostReportsUnexecutedInputsBeforeTheNextSuccessfulEcho() async throws {
    let peer = OfferPeer()
    peer.rejectEchoOnce = 1
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        inject: { _ in false }, injectKey: { $0.code == "KeyB" }, makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("KeyA"))))
    deliver(.message(InputMessage(2, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(3, .keyDown("KeyB"))))

    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    var wireMessages: [String] = []
    for await reply in peer.echoes.stream {
        wireMessages.append(String(decoding: try encoder.encode(reply), as: UTF8.self))
        if reply.eventID == 3 { break }
    }
    #expect(wireMessages == [
        #"{"eventID":1,"type":"inputNotExecuted"}"#,
        #"{"eventID":2,"type":"inputNotExecuted"}"#,
        #"{"eventID":3,"type":"inputEcho"}"#,
    ])
    #expect(!peer.closed)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostRetriesRejectedEchoWithoutReorderingLaterEchoes() async throws {
    let peer = OfferPeer()
    peer.rejectEchoOnce = 2
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { _ in true }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(2, .move(CGPoint(x: 0.5, y: 0.5)))))
    deliver(.message(InputMessage(3, .up(.left, 1, .zero))))

    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [1, 2, 3])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func sustainedEchoBackpressureEndsSessionAndReleasesHeldInput(rejectFirstKeyUp: Bool) async throws {
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    var peers = [peer, nextPeer]
    var rejectedEchoes: [InputMessage] = []
    peer.acceptsEcho = {
        rejectedEchoes.append($0)
        return false
    }
    var nextEchoes: [InputMessage] = []
    nextPeer.acceptsEcho = {
        nextEchoes.append($0)
        return true
    }
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [])
    let capture = Capture()
    var rejectKeyUp = rejectFirstKeyUp
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(), inject: mouse.post, injectKey: { event in
            if !event.isDown, rejectKeyUp {
                rejectKeyUp = false
                return false
            }
            return keyboard.post(event)
        },
        makePeer: { _, _ in peers.removeFirst() }, send: { sent.append($0) }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "blocked", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let corner = CGPoint(x: 1, y: 1)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    for id in UInt64(3)...255 {
        let action: InputMessage.Action = id.isMultiple(of: 2) ? .move(corner) : .keyDown("ShiftLeft", repeatKey: true)
        deliver(.message(InputMessage(id, action)))
    }
    try await waitFor { keyboard.posted.count + mouse.posted.count >= 255 && rejectedEchoes.count >= 2 }
    #expect(keyboard.posted.count + mouse.posted.count == 255)
    #expect(!peer.closed)
    #expect(rejectedEchoes.count >= 2)
    #expect(rejectedEchoes.allSatisfy { $0 == InputMessage(1, .echo) })

    deliver(.message(InputMessage(255, .up(.left, 1, .zero))))
    // The unpaired key-up supplies the 256th result even though nothing was injected.
    deliver(.message(InputMessage(256, .keyUp("KeyA"))))
    deliver(.message(InputMessage(257, .echo)))
    deliver(.message(InputMessage(258, .move(corner))))
    deliver(.message(InputMessage(259, .down(.right, 1, .zero))))
    try await waitFor { peer.closed || mouse.posted.last?.kind == .down(.right) }
    #expect(peer.closed)
    #expect(host.state == .disconnected(.networkInterrupted))
    await host.close()
    #expect(capture.sink == nil)
    #expect(peer.onInput == nil)
    #expect(sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "blocked", reason: .networkInterrupted)),
    ])
    #expect(keyboard.posted.last?.code == "ShiftLeft")
    #expect(keyboard.posted.last?.isDown == false)
    #expect(!rejectKeyUp)
    #expect(mouse.posted.last?.kind == .up(.left))
    #expect(mouse.posted.last?.flags == [])
    #expect(mouse.posted.last?.point == mouse.posted.dropLast().last?.point)
    #expect(keyboard.posted.count + mouse.posted.count == 257)

    let attemptsAfterClose = rejectedEchoes.count
    deliver(.message(InputMessage(260, .keyDown("KeyB"))))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    let nextInput = try #require(nextPeer.onInput)
    nextInput(.message(InputMessage(1, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 1, from: nextPeer.echoes.stream) == [1])
    try await Task.sleep(for: .milliseconds(120))
    #expect(rejectedEchoes.count == attemptsAfterClose)
    #expect(nextEchoes == [InputMessage(1, .echo)])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func hostDiscardsQueuedInputOnOverflowOrChannelClose(overflows: Bool, releasesAll: Bool) async throws {
    let peer = OfferPeer()
    let nextPeer = OfferPeer()
    var peers = [peer, nextPeer]
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [])
    let rejectedKeyUp = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    var sent: [SignalingMessage] = []
    var results: [InputMessage] = []
    peer.acceptsEcho = {
        results.append($0)
        return true
    }
    let capture = Capture()
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(), inject: mouse.post, injectKey: { event in
            let posted = keyboard.post(event)
            if !posted && !event.isDown { rejectedKeyUp.continuation.yield() }
            return posted
        }, makePeer: { _, _ in peers.removeFirst() }, send: { sent.append($0) }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(2, .down(.left, 1, .zero))))
    try #require(await echoIDs(through: 2, from: peer.echoes.stream) == [1, 2])

    keyboard.permitted = false
    mouse.blockedReleases.insert(.left)
    deliver(.message(InputMessage(3, releasesAll ? .releaseAll : .keyUp("ShiftLeft"))))
    var rejected = rejectedKeyUp.stream.makeAsyncIterator()
    _ = await rejected.next()

    let transitions: [InputMessage.Action] = [.keyDown("KeyB"), .down(.right, 1, .zero), .releaseAll]
    for (index, id) in (UInt64(4)...258).enumerated() {
        deliver(.message(InputMessage(id, transitions[index % transitions.count])))
    }
    deliver(.message(InputMessage(259, .move(.zero))))
    deliver(.message(InputMessage(260, .move(CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(260, .releaseAll)))
    deliver(.message(InputMessage(261, .echo)))
    let expectedResults = [InputMessage(1, .echo), InputMessage(2, .echo), InputMessage(259, .notExecuted)]
    #expect(results == expectedResults)
    #expect(!peer.closed)
    #expect(peer.onInput != nil)

    let overflowEnd = SignalingMessage(.sessionEnded(sessionID: "first", reason: .networkInterrupted))
    if overflows {
        deliver(.message(InputMessage(261, .releaseAll)))
        #expect(peer.closed)
        #expect(host.state == .disconnected(.networkInterrupted))
        try await waitFor { capture.sink == nil && sent.contains(overflowEnd) }
        #expect(keyboard.posted.map(\.isDown) == [true])
        #expect(mouse.posted.map(\.kind) == [.down(.left)])
    } else {
        deliver(.closed)
        #expect(peer.onInput == nil)
        keyboard.permitted = true
        mouse.blockedReleases.removeAll()
        try await waitFor { mouse.posted.count >= 2 }
        #expect(keyboard.posted.map(\.code) == ["ShiftLeft", "ShiftLeft"])
        #expect(keyboard.posted.map(\.isDown) == [true, false])
        #expect(mouse.posted.map(\.kind) == [.down(.left), .up(.left)])
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
        try await waitFor { capture.sink == nil }
    }
    #expect(peer.onInput == nil)
    #expect(capture.sink == nil)
    #expect(sent.filter { $0.kind == .sessionEnded } == (overflows ? [overflowEnd] : []))

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    let deliverNext = try #require(nextPeer.onInput)
    deliver(.message(InputMessage(262, .down(.right, 1, .zero))))
    keyboard.permitted = true
    mouse.blockedReleases.removeAll()
    deliverNext(.message(InputMessage(1, .keyDown("KeyA"))))
    try #require(await echoIDs(through: 1, from: nextPeer.echoes.stream) == [1])
    #expect(keyboard.posted.map(\.code) == ["ShiftLeft", "ShiftLeft", "KeyA"])
    #expect(keyboard.posted.map(\.isDown) == [true, false, true])
    #expect(keyboard.posted.last?.flags == [])
    #expect(mouse.posted.map(\.kind) == [.down(.left), .up(.left)])
    #expect(mouse.posted.last?.point == CGPoint(x: -400, y: 50))
    #expect(results == expectedResults)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostDrainsQueuedTransitionsInOrderAfterReleaseRetry() async throws {
    enum Injection: Equatable {
        case mouse(PostedMouseEvent.Kind, CGPoint)
        case key(String, isDown: Bool)
    }

    let peer = OfferPeer()
    let firstReleaseAttempt = AsyncStream.makeStream(of: Void.self)
    var rejectLeftUp = true
    var injected: [Injection] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), inject: { event in
        if event.kind == .up(.left), rejectLeftUp {
            rejectLeftUp = false
            firstReleaseAttempt.continuation.yield()
            return false
        }
        injected.append(.mouse(event.kind, event.point))
        return true
    }, injectKey: { event in
        injected.append(.key(event.code, isDown: event.isDown))
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    deliver(.message(InputMessage(2, .up(.left, 1, .zero))))
    var attempts = firstReleaseAttempt.stream.makeAsyncIterator()
    _ = await attempts.next()

    deliver(.message(InputMessage(3, .move(CGPoint(x: 0.1, y: 0.1)))))
    deliver(.message(InputMessage(4, .move(CGPoint(x: 0.2, y: 0.2)))))
    deliver(.message(InputMessage(4, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(5, .keyDown("ShiftLeft"))))
    deliver(.message(InputMessage(6, .down(.right, 1, .zero))))
    deliver(.message(InputMessage(7, .move(CGPoint(x: 0.3, y: 0.3)))))
    deliver(.message(InputMessage(99, .notExecuted)))
    deliver(.message(InputMessage(8, .move(CGPoint(x: 1, y: 1)))))
    deliver(.message(InputMessage(9, .keyUp("ShiftLeft"))))
    deliver(.message(InputMessage(10, .releaseAll)))
    deliver(.message(InputMessage(11, .keyDown("KeyA"))))

    var results: [InputMessage] = []
    for await result in peer.echoes.stream {
        results.append(result)
        if result.eventID == 11 { break }
    }
    #expect(results.filter { $0.action == .notExecuted }.map(\.eventID) == [3, 7])
    #expect(results.filter { $0.action == .echo }.map(\.eventID) == [2, 4, 5, 6, 8, 9, 10, 11])
    let origin = CGPoint(x: -400, y: 50)
    let corner = CGPoint(x: 399, y: 499)
    #expect(injected == [
        .mouse(.down(.left), origin), .mouse(.up(.left), origin), .mouse(.move, CGPoint(x: -240, y: 140)),
        .key("ShiftLeft", isDown: true), .mouse(.down(.right), origin), .mouse(.drag(.right), corner),
        .key("ShiftLeft", isDown: false), .mouse(.up(.right), corner), .key("KeyA", isDown: true),
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatedHostCloseWaitsForSessionCleanup() async throws {
    let peer = OfferPeer()
    let stopping = AsyncStream.makeStream(of: Void.self)
    let continueStop = AsyncStream.makeStream(of: Void.self)
    let capture = Capture(beforeStopping: {
        stopping.continuation.yield()
        var resume = continueStop.stream.makeAsyncIterator()
        _ = await resume.next()
    })
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let first = Task { await host.close() }
    var stops = stopping.stream.makeAsyncIterator()
    _ = await stops.next()

    let requested = AsyncStream.makeStream(of: Void.self)
    let second = Task {
        requested.continuation.yield()
        await host.close()
        return peer.closed && capture.sink == nil
    }
    var requests = requested.stream.makeAsyncIterator()
    _ = await requests.next()
    continueStop.continuation.finish()

    #expect(await second.value)
    await first.value
}

@MainActor private func echoIDs(through end: UInt64, from stream: AsyncStream<InputMessage>) async -> [UInt64] {
    // The peer yields echoes on the main actor; reading there keeps the wait off the cooperative thread pool.
    let reader = Task {
        var received: [UInt64] = []
        for await message in stream where message.action == .echo {
            received.append(message.eventID)
            if message.eventID == end { break }
        }
        return received
    }
    // Only keeps a missing echo from hanging the test; a loaded machine can delay a present one by seconds.
    let limit = Task {
        try await Task.sleep(for: .seconds(30))
        reader.cancel()
    }
    defer { limit.cancel() }
    return await reader.value
}

@MainActor private final class RecordingKeyboardInjector {
    var permitted = true
    private(set) var posted: [PostedKeyEvent] = []
    let released = AsyncStream.makeStream(of: Void.self)

    func post(_ event: PostedKeyEvent) -> Bool {
        guard permitted else { return false }
        posted.append(event)
        if !event.isDown { released.continuation.yield() }
        return true
    }
}

@MainActor private final class ReleaseAttempts {
    private var lastAttempt: ContinuousClock.Instant?
    private var lastGapReachedBackgroundInterval = false
    private(set) var sawBackgroundRetry = false

    func record() {
        let now = ContinuousClock.now
        // Observe the 250 ms background cadence twice to tolerate an isolated scheduler delay.
        if let lastAttempt {
            let gapReachedBackgroundInterval = lastAttempt.duration(to: now) >= .milliseconds(250)
            if gapReachedBackgroundInterval && lastGapReachedBackgroundInterval { sawBackgroundRetry = true }
            lastGapReachedBackgroundInterval = gapReachedBackgroundInterval
        }
        lastAttempt = now
    }
}

@MainActor private final class RecordingMouseInjector {
    var blockedReleases: Set<MouseButton>
    private(set) var posted: [PostedMouseEvent] = []
    let rejectedRelease = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))

    init(blockedReleases: Set<MouseButton>) {
        self.blockedReleases = blockedReleases
    }

    func post(_ event: PostedMouseEvent) -> Bool {
        if case .up(let button) = event.kind, blockedReleases.contains(button) {
            rejectedRelease.continuation.yield()
            return false
        }
        posted.append(event)
        return true
    }
}

@MainActor private final class OfferPeer: HostSessionPeer {
    let transferChannel: (any TransferChannel)? = nil
    var report = PeerStatistics()
    var encoderLog: VideoEncoderLog?
    var encoderAcceleration: VideoEncoderAcceleration { encoderLog?.acceleration ?? .unknown }
    var videoDiagnostics: [HostVideoDiagnostics] = []
    var acceptsVideoDiagnostics = true
    func readStatistics() async -> PeerStatistics { report }
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool {
        guard hasInputBufferCapacity, acceptsVideoDiagnostics else { return false }
        videoDiagnostics.append(sample)
        return true
    }
    private(set) var captureStatuses: [HostCaptureStatus] = []
    private(set) var goServiceWarnings: [Bool] = []
    func sendGoServiceWarning(_ visible: Bool) -> Bool {
        guard hasInputBufferCapacity else { return false }
        goServiceWarnings.append(visible)
        return true
    }
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool {
        guard hasInputBufferCapacity else { return false }
        captureStatuses.append(status)
        return true
    }
    var beforeFinalStatistics: (() -> Void)?
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> {
        let final = report
        guard let beforeFinalStatistics else {
            close()
            return Task { final }
        }
        self.beforeFinalStatistics = nil
        return Task {
            beforeFinalStatistics()
            close()
            return final
        }
    }
    var acceptsCursor = true
    var shapes: [CursorShape] = []
    func sendCursor(_ shape: CursorShape) -> Bool {
        guard acceptsCursor else { return false }
        shapes.append(shape)
        return true
    }

    let video: VideoSink
    var channelLabels: [String] = []
    var steps: [String] = []
    var beforeAnswer: (() async -> Void)?
    private(set) var appliedCandidates: [ICECandidate] = []
    var selectedPair: PeerStatistics.CandidatePair?
    var selectedPairAfterRemoteCandidate: PeerStatistics.CandidatePair?
    var onReadSelectedPair: (() async -> PeerStatistics.CandidatePair?)?
    private let pathMonitor = ICEPathMonitor()
    var onPathChange: PeerPathHandler? {
        get { pathMonitor.onPathChange }
        set { pathMonitor.onPathChange = newValue }
    }
    let localCandidates: AsyncStream<ICECandidate>
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    var hasInputBufferCapacity = true
    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    var acceptsEcho: (InputMessage) -> Bool = { _ in true }
    var rejectEchoOnce: UInt64?
    var beforeOffer: @MainActor () async throws -> Void = {}
    private(set) var videoConfiguration: SharedDisplayVideoConfiguration?

    func sendInput(_ message: InputMessage) -> Bool {
        guard acceptsEcho(message) else { return false }
        if message.eventID == rejectEchoOnce {
            rejectEchoOnce = nil
            return false
        }
        echoes.continuation.yield(message)
        return true
    }

    init(localCandidates: AsyncStream<ICECandidate> = AsyncStream { $0.finish() }, video: VideoSink = VideoSink()) {
        self.localCandidates = localCandidates
        self.video = video
    }

    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        videoConfiguration = configuration
        return video
    }

    func createDataChannel(label: String) throws {
        channelLabels.append(label)
    }

    func makeOffer() async throws -> String {
        try await beforeOffer()
        return "local-offer"
    }

    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .answer)
        steps.append(sdp)
        await beforeAnswer?()
    }

    func makeAnswer() async throws -> String { throw UnexpectedCall.makeAnswer }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {
        steps.append(candidate.candidate)
        if let selectedPairAfterRemoteCandidate {
            selectedPair = selectedPairAfterRemoteCandidate
            await pathMonitor.refreshAfterRemoteRelayCandidate(readSelectedPair: readSelectedPair)
        }
        appliedCandidates.append(candidate)
    }

    func selectICEPair(_ local: ICECandidateType, _ remote: ICECandidateType) async {
        selectedPair = .init(localType: local, remoteType: remote, roundTripTimeSeconds: nil)
        await pathMonitor.report(PeerPath(localCandidateType: local, remoteCandidateType: remote))
    }

    func simulateICEInterruption() async {
        await pathMonitor.refreshAfterDisconnection(readSelectedPair: readSelectedPair)
    }

    private func readSelectedPair() async -> PeerStatistics.CandidatePair? {
        if let onReadSelectedPair { return await onReadSelectedPair() }
        return selectedPair
    }

    private(set) var sessionEndsSent: [DisconnectReason] = []
    func sendSessionEnd(reason: DisconnectReason) -> Bool {
        guard !closed else { return false }
        sessionEndsSent.append(reason)
        return true
    }

    private(set) var closed = false
    func close() {
        pathMonitor.close()
        steps.append("close")
        closed = true
    }

    private enum UnexpectedCall: Error {
        case makeAnswer
    }
}

private final class VideoSink: SharedDisplayVideoSink {
    private let beforeCapture: @Sendable () -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    // Like the encoder, a frame carries a receipt only while the controller's receipt channel is open.
    let confirmsDelivery: Mutex<Bool>
    var confirmsRefinementDelivery: Bool { confirmsDelivery.withLock { $0 } }
    private let frames = Mutex(0)
    var frameCount: Int { frames.withLock { $0 } }
    let dropsVideo = Mutex(false)
    struct Receipt {
        let time: ContinuousClock.Instant
        let keyFrame: Bool
        let pixel: UInt8?
    }
    private let received = Mutex<[Receipt]>([])
    var receivedFrameCount: Int { received.withLock { $0.count } }
    var latestReceipt: Receipt? { received.withLock { $0.last } }
    var receipts: [Receipt] { received.withLock { $0 } }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         confirmsRefinementDelivery: Bool = false,
         beforeCapture: @escaping @Sendable () -> Void = {}) {
        self.beforeCapture = beforeCapture
        self.now = now
        confirmsDelivery = Mutex(confirmsRefinementDelivery)
    }

    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool {
        beforeCapture()
        frames.withLock { $0 += 1 }
        options.onEncoded?(nil)
        if !dropsVideo.withLock({ $0 }) {
            var pixel: UInt8?
            if CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess {
                pixel = CVPixelBufferGetBaseAddress(buffer)?.load(as: UInt8.self)
                CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            }
            received.withLock { $0.append(.init(time: now(), keyFrame: options.forceKeyFrame, pixel: pixel)) }
            if confirmsRefinementDelivery { options.onDelivered?() }
        }
        return true
    }
}

private func testVideoBuffer() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    return try #require(buffer)
}

@MainActor private final class Capture: DisplayCapture {
    var frameCounts = CaptureFrameCounts()
    static let initialDisplay = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    )
    var mainDisplay: SharedDisplayConfiguration? = initialDisplay
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    var check: @MainActor () async throws -> Void = {}
    var begin: @MainActor () async throws -> Void = {}
    var startError: Error?
    /// Counts the first frame ScreenCaptureKit delivers after each successful start.
    var deliversFrameOnStart = false
    var sink: (any SharedDisplayVideoSink)?
    var onStaticRefresh: (() -> Void)?
    func refreshStaticFrame() { onStaticRefresh?() }
    private(set) var outputSize: CGSize?
    private(set) var videoConfiguration: SharedDisplayVideoConfiguration?
    private(set) var startedDisplayIDs: [CGDirectDisplayID] = []
    var startCount: Int { startedDisplayIDs.count }
    var beforeStop: (() async -> Void)?
    let displayBounds: CGRect? = CGRect(x: -400, y: 50, width: 800, height: 450)

    init(beforeStopping: @escaping @MainActor () async -> Void = {}) {
        beforeStop = beforeStopping
    }

    func checkScreenRecording() async throws { try await check() }

    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        startedDisplayIDs.append(displayID)
        videoConfiguration = configuration
        outputSize = mainDisplay.flatMap { configuration.captureSize(for: $0.pixelSize) }
        if let startError { throw startError }
        try await begin()
        self.sink = sink
        if deliversFrameOnStart { frameCounts.delivered += 1 }
    }

    func stop() async {
        await beforeStop?()
        sink = nil
    }

    func expectFrameDelivered(to video: VideoSink) throws {
        let sink = try #require(sink)
        let before = video.frameCount
        sink.capture(try testVideoBuffer(), timestampNanoseconds: 1)
        #expect(video.frameCount == before + 1)
    }
}

@Test @MainActor func hostReportsCurrentPermissionsAndRejectsBeforeCapture() async throws {
    let cases: [(Bool, Bool, DisconnectReason?)] = [
        (false, false, .hostPermissionsMissing), (true, false, .hostAccessibilityMissing),
        (false, true, .hostScreenRecordingMissing), (true, true, nil),
    ]
    for (screen, accessibility, reason) in cases {
        let capture = Capture()
        var sent: [SignalingMessage] = []
        let access = PermissionAccess(screenRecording: screen, accessibility: accessibility)
        let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                     send: { sent.append($0) })
        try await waitForPermissions(
            HostPermissions(screenRecording: screen ? .available : .missing, accessibility: accessibility),
            on: host
        )
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session", iceServers: [])))
        if let reason {
            #expect(sent.last?.payload == .sessionEnded(sessionID: "session", reason: reason))
            #expect(capture.startCount == 0)
        } else {
            #expect(sent.last?.payload == .offer(sessionID: "session", sdp: "local-offer"))
        }
    }
}

@MainActor private func grantedHostPermissions() -> PermissionAccess {
    PermissionAccess(screenRecording: true, accessibility: true)
}

@MainActor private final class PermissionAccess: HostPermissionAccess {
    var screenRecordingGranted: Bool
    var accessibilityGranted: Bool {
        get {
            onAccessibilityCheck()
            return accessibility
        }
        set { accessibility = newValue }
    }
    private var accessibility: Bool
    var onAccessibilityCheck: () -> Void = {}
    var onRequest: (PrivacySettings) -> Void = { _ in }
    private(set) var requested: [PrivacySettings] = []
    private(set) var destinations: [String] = []
    var resetResult = AccessibilityResetResult.reset
    private(set) var resets = 0

    init(screenRecording: Bool, accessibility: Bool) {
        screenRecordingGranted = screenRecording
        self.accessibility = accessibility
    }

    func requestAuthorization(_ permission: PrivacySettings) {
        requested.append(permission)
        onRequest(permission)
    }

    func openSettings(_ url: URL) {
        destinations.append(url.absoluteString)
    }

    func resetAccessibility() async -> AccessibilityResetResult {
        resets += 1
        return resetResult
    }
}

@Test @MainActor func hostChecksNewScreenGrantWithoutAnOpenView() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = { throw DisplayCaptureError.screenRecordingDenied }
    let host = HostSessionEngine(
        capture: capture, notifications: RecordingHostNotifications(), access: access,
        makePeer: { _, _ in OfferPeer() }, send: { _ in }
    )
    try await waitFor { host.notificationPermissionStatus == .enabled }
    #expect(host.permissions.screenRecording == .missing)
    #expect(host.permissions.screenRecordingStatus == .disabled)
    #expect(host.menuStatus(goService: .connected).permissions.detail == "屏幕录制未授权")
    #expect(host.menuStatus(goService: .connected).permissions.action == .openPermissions)

    access.screenRecordingGranted = true
    try await waitForPermissions(HostPermissions(screenRecording: .needsRestart, accessibility: true), on: host)
    #expect(host.permissions.screenRecordingStatus == .needsRestart)
    #expect(host.screenRecordingActions == [.restart])
    #expect(host.menuStatus(goService: .connected).permissions.detail == "屏幕录制需重启生效")
    #expect(host.menuStatus(goService: .connected).permissions.action == .openPermissions)
    #expect(host.permissions.requiresGuidance)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func hostRecoversAccessibilityFromThePermissionRow(resetSucceeded: Bool) async throws {
    let result: AccessibilityResetResult = resetSucceeded ? .reset : .commandCopied
    let access = PermissionAccess(screenRecording: true, accessibility: false)
    access.resetResult = result
    let host = HostSessionEngine(
        capture: Capture(), notifications: RecordingHostNotifications(), access: access,
        makePeer: { _, _ in OfferPeer() }, send: { _ in }
    )
    try await waitForPermissions(HostPermissions(screenRecording: .available, accessibility: false), on: host)
    try await waitFor { host.notificationPermissionStatus == .enabled }
    #expect(host.permissions.accessibilityStatus == .disabled)
    #expect(host.accessibilityActions == [.authorize, .resetAccessibility])
    #expect(host.menuStatus(goService: .connected).permissions.detail == "辅助功能未授权")
    #expect(host.menuStatus(goService: .connected).permissions.action == .openPermissions)

    host.requestPermission(.accessibility)
    #expect(host.accessibilityActions == [.authorize, .resetAccessibility])
    host.requestPermission(.accessibility)
    #expect(access.requested == [.accessibility, .accessibility])
    await host.resetAccessibility()
    #expect(access.resets == 1)
    #expect(host.accessibilityResetResult == result)
    #expect(access.destinations == Array(repeating: PrivacySettings.accessibility.url.absoluteString, count: 3))
    #expect(access.requested == Array(repeating: .accessibility, count: resetSucceeded ? 3 : 2))

    access.accessibilityGranted = true
    try await waitForPermissions(HostPermissions(screenRecording: .available, accessibility: true), on: host)
    #expect(host.permissions.accessibilityStatus == .enabled)
    #expect(host.menuStatus(goService: .connected).permissions.detail == "全部正常")
    #expect(host.menuStatus(goService: .connected).permissions.action == nil)
    #expect(host.accessibilityActions.isEmpty)
}

@Test @MainActor func hostRequestsMissingPermissionsAndRefreshesAfterRequest() {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    access.onRequest = { [weak access] permission in
        if permission == .accessibility { access?.accessibilityGranted = true }
    }
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    #expect(host.permissions.requiresGuidance)

    host.requestPermission(.screenRecording)
    host.requestPermission(.accessibility)

    #expect(access.requested == [.screenRecording, .accessibility])
    #expect(host.permissions.accessibility)
    #expect(host.screenRecordingActions == [.authorize, .restart])
}

@Test @MainActor func hostOpensTheRequestedPrivacySettingsPage() {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })

    host.requestPermission(.screenRecording)
    host.requestPermission(.accessibility)

    #expect(access.destinations == [
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
    ])
}

@Test @MainActor func newlyGrantedScreenRecordingNeedsRestartBeforeSession() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = { throw DisplayCaptureError.screenRecordingDenied }
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    access.screenRecordingGranted = true
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "pending", iceServers: [])))
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(sent.last?.payload == .sessionEnded(sessionID: "pending", reason: .hostScreenRecordingMissing))
}

@Test @MainActor func capturePermissionDenialEndsOnlyTheSession() async throws {
    let capture = Capture()
    capture.startError = DisplayCaptureError.screenRecordingDenied
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    for id in ["first", "second"] {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: id, iceServers: [])))
        #expect(sent.last?.payload == .sessionEnded(sessionID: id, reason: .hostScreenRecordingMissing))
    }
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(peer.closed)
}

@Test @MainActor func usableNewScreenGrantCanStartSessionWithoutRestart() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    #expect(host.permissions.screenRecording == .missing)
    access.screenRecordingGranted = true
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "ready", iceServers: [])))
    #expect(sent.last?.payload == .offer(sessionID: "ready", sdp: "local-offer"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func newScreenGrantStaysUnavailableUntilCaptureIsVerified() async throws {
    let checks = SuspendedAdapterCalls()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = checks.start
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() }, send: { _ in })
    var started = checks.started.stream.makeAsyncIterator()
    defer { checks.finishPending() }

    access.onRequest = { [weak access] permission in
        if permission == .screenRecording { access?.screenRecordingGranted = true }
    }
    host.requestPermission(.screenRecording)
    #expect(host.permissions.screenRecording == .checking)
    let check = try #require(await started.next())
    #expect(host.permissions.screenRecording == .checking)

    checks.finish(check)
    try await waitForPermissions(HostPermissions(screenRecording: .available, accessibility: true), on: host)
}

@Test @MainActor func pendingScreenCheckDoesNotReportAMissingScreenGrant() async throws {
    let access = PermissionAccess(screenRecording: true, accessibility: false)
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    try #require(host.permissions.screenRecording == .checking)

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "missing-ax", iceServers: [])))

    #expect(sent.last?.payload == .sessionEnded(sessionID: "missing-ax", reason: .hostAccessibilityMissing))
}

@Test @MainActor func successfulSessionCaptureCanVerifyAGrantAfterATransientCheckFailure() async throws {
    let capture = Capture()
    capture.check = { throw ProbeFailure.transient }
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "retry-capture", iceServers: [])))

    #expect(sent.last?.payload == .offer(sessionID: "retry-capture", sdp: "local-offer"))
    #expect(host.permissions.screenRecording == .available)
}

private enum ProbeFailure: Error {
    case transient
}

@Test(.timeLimit(.minutes(1))) @MainActor func pollingDuringSessionCaptureDoesNotOverrideItsVerification() async throws {
    let starting = SuspendedAdapterCalls()
    let capture = Capture()
    let access = grantedHostPermissions()
    var startingCapture = false
    capture.check = {
        if startingCapture { throw DisplayCaptureError.screenRecordingDenied }
        throw ProbeFailure.transient
    }
    capture.begin = {
        startingCapture = true
        try await starting.start()
    }
    let host = HostSessionEngine(capture: capture, access: access,
                                 makePeer: { _, _ in OfferPeer() }, send: { _ in })
    var starts = starting.started.stream.makeAsyncIterator()
    defer { starting.finishPending() }

    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "starting", iceServers: [])))
    }
    let start = try #require(await starts.next())
    access.accessibilityGranted = false
    try await waitForPermissions(HostPermissions(screenRecording: .checking, accessibility: false), on: host)
    access.accessibilityGranted = true
    starting.finish(start)
    try await request.value

    #expect(host.permissions.screenRecording == .available)
}

@Test(.timeLimit(.minutes(1))) @MainActor func staleScreenDenialCannotUndoAVerifiedGrant() async throws {
    let checks = SuspendedAdapterCalls()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    let failedChecks = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    capture.check = {
        do { try await checks.start() }
        catch {
            failedChecks.continuation.yield()
            throw error
        }
    }
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    var started = checks.started.stream.makeAsyncIterator()
    defer { checks.finishPending() }

    access.onRequest = { [weak access] permission in
        if permission == .screenRecording { access?.screenRecordingGranted = true }
    }
    host.requestPermission(.screenRecording)
    let oldCheck = try #require(await started.next())
    access.screenRecordingGranted = false
    try await waitForPermissions(HostPermissions(screenRecording: .missing, accessibility: true), on: host)

    host.requestPermission(.screenRecording)
    let newCheck = try #require(await started.next())
    checks.finish(newCheck)
    try await waitForPermissions(HostPermissions(screenRecording: .available, accessibility: true), on: host)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "regranted", iceServers: [])))
    #expect(sent.last?.payload == .offer(sessionID: "regranted", sdp: "local-offer"))

    var failures = failedChecks.stream.makeAsyncIterator()
    checks.finish(oldCheck, error: DisplayCaptureError.screenRecordingDenied)
    _ = try #require(await failures.next())
    #expect(host.permissions.screenRecording == .available)
}

@Test(.timeLimit(.minutes(1))) @MainActor func screenRevocationRejectsSessionWhileItsCheckIsSuspended() async throws {
    let checks = SuspendedAdapterCalls()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = checks.start
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    var starts = checks.started.stream.makeAsyncIterator()
    access.screenRecordingGranted = true
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "revoked", iceServers: [])))
    }
    defer { checks.finishPending() }
    _ = try #require(await starts.next())

    access.screenRecordingGranted = false
    let rejection = SignalingMessage(.sessionEnded(sessionID: "revoked", reason: .hostScreenRecordingMissing))
    try await waitFor { !sent.isEmpty }
    #expect(host.permissions.screenRecording == .missing)
    #expect(sent == [rejection])

    checks.finishPending()
    try await request.value
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func accessibilityRevokedDuringCaptureRejectsTheSession(captureFails: Bool) async throws {
    let starting = SuspendedAdapterCalls()
    let access = grantedHostPermissions()
    let capture = Capture()
    capture.begin = starting.start
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    var starts = starting.started.stream.makeAsyncIterator()
    defer { starting.finishPending() }
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "revoked", iceServers: [])))
    }
    let start = try #require(await starts.next())

    access.accessibilityGranted = false
    starting.finish(start, error: captureFails ? ProbeFailure.transient : nil)
    try await request.value

    #expect(sent.map(\.payload) == [.sessionEnded(sessionID: "revoked", reason: .hostAccessibilityMissing)])
    #expect(host.permissions.accessibility == false)
    #expect(capture.sink == nil)
    #expect(peer.closed)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func screenRevokedWhilePreparingOfferRejectsTheSession(offerFails: Bool) async throws {
    let offering = SuspendedAdapterCalls()
    let access = grantedHostPermissions()
    let capture = Capture()
    let peer = OfferPeer()
    peer.beforeOffer = offering.start
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    var offers = offering.started.stream.makeAsyncIterator()
    defer { offering.finishPending() }
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "revoked", iceServers: [])))
    }
    let offer = try #require(await offers.next())
    access.screenRecordingGranted = false
    offering.finish(offer, error: offerFails ? ProbeFailure.transient : nil)
    try await request.value

    #expect(sent.map(\.payload) == [.sessionEnded(sessionID: "revoked", reason: .hostScreenRecordingMissing)])
    #expect(capture.sink == nil)
    #expect(peer.closed)
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionEndDuringCaptureStartupStopsCaptureWithoutAnOffer() async throws {
    let starting = SuspendedAdapterCalls()
    let ending = AsyncStream.makeStream(of: Void.self)
    let capture = Capture()
    capture.begin = starting.start
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    var starts = starting.started.stream.makeAsyncIterator()
    defer { starting.finishPending() }
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "starting", iceServers: [])))
    }
    let start = try #require(await starts.next())
    let end = Task {
        ending.continuation.yield()
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "starting", reason: .controllerDisconnected)))
    }
    var ends = ending.stream.makeAsyncIterator()
    _ = try #require(await ends.next())
    starting.finish(start)
    try await end.value
    try await request.value
    try await waitFor { capture.sink == nil && peer.closed }

    #expect(host.state == .disconnected(.controllerDisconnected))
    #expect(sent.isEmpty)
    #expect(capture.sink == nil)
    #expect(peer.closed)
}

@Test(.timeLimit(.minutes(1))) @MainActor func regrantDuringOfferWaitsForCurrentVerification() async throws {
    let offer = SuspendedAdapterCalls()
    let checks = SuspendedAdapterCalls()
    let access = grantedHostPermissions()
    let capture = Capture()
    let peer = OfferPeer()
    peer.beforeOffer = offer.start
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in peer },
                                 send: { sent.append($0) })
    var offers = offer.started.stream.makeAsyncIterator()
    var probes = checks.started.stream.makeAsyncIterator()
    defer {
        offer.finishPending()
        checks.finishPending()
    }
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "regranted", iceServers: [])))
    }
    let preparation = try #require(await offers.next())
    access.screenRecordingGranted = false
    try await waitForPermissions(HostPermissions(screenRecording: .missing, accessibility: true), on: host)
    access.onRequest = { [weak access] _ in access?.screenRecordingGranted = true }
    capture.check = checks.start
    host.requestPermission(.screenRecording)
    let newProbe = try #require(await probes.next())
    offer.finish(preparation)
    checks.finish(newProbe, error: DisplayCaptureError.screenRecordingDenied)
    try await request.value

    #expect(sent.map(\.payload) == [.sessionEnded(sessionID: "regranted", reason: .hostScreenRecordingMissing)])
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(capture.sink == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingRetriesCaptureAfterAnObsoleteScreenDenial() async throws {
    let starting = SuspendedAdapterCalls()
    let access = grantedHostPermissions()
    let capture = Capture()
    var suspendFirstStart = true
    capture.begin = {
        if suspendFirstStart {
            suspendFirstStart = false
            try await starting.start()
        }
    }
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        starting.finishPending()
    }
    var starts = starting.started.stream.makeAsyncIterator()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "regranted", iceServers: [])))
    let oldStart = try #require(await starts.next())

    access.screenRecordingGranted = false
    try await waitForPermissions(HostPermissions(screenRecording: .missing, accessibility: true), on: host)
    access.onRequest = { [weak access] _ in access?.screenRecordingGranted = true }
    host.requestPermission(.screenRecording)
    let verified = HostPermissions(screenRecording: .available, accessibility: true)
    try await waitForPermissions(verified, on: host)
    starting.finish(oldStart, error: DisplayCaptureError.screenRecordingDenied)

    try await waitFor { connection.sent.count >= 2 }
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        .offer(sessionID: "regranted", sdp: "local-offer"),
    ])
    #expect(host.permissions == verified)
    #expect(capture.sink != nil)

    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "regranted", reason: .controllerDisconnected)))
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    try await waitFor { connection.sent.count >= 3 }
    #expect(connection.sent.last?.payload == .offer(sessionID: "next", sdp: "local-offer"))
    connection.incoming.continuation.finish()
    try await signaling.value
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func signalingVerifiesTheCurrentGrantAfterATransientProbeFailure(duringCapture: Bool) async throws {
    let preparing = SuspendedAdapterCalls()
    let checking = SuspendedAdapterCalls()
    let access = grantedHostPermissions()
    let capture = Capture()
    let peer = OfferPeer()
    var regranted = false
    var currentGrantVerified = false
    capture.begin = {
        if regranted {
            currentGrantVerified = true
        } else if duringCapture {
            try await preparing.start()
        }
    }
    if !duringCapture { peer.beforeOffer = preparing.start }
    let connection = HostSignalingConnection()
    let offer = SignalingMessage(.offer(sessionID: "regranted", sdp: "local-offer"))
    var verifiedAtOffer = false
    connection.beforeReturningFromSend = { message in
        if message == offer { verifiedAtOffer = currentGrantVerified }
    }
    let host = HostSessionEngine(capture: capture, access: access, inject: { _ in true },
                                 makePeer: { _, _ in peer }, send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        preparing.finishPending()
        checking.finishPending()
    }
    var preparations = preparing.started.stream.makeAsyncIterator()
    var probes = checking.started.stream.makeAsyncIterator()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "regranted", iceServers: [])))
    let preparation = try #require(await preparations.next())
    access.screenRecordingGranted = false
    try await waitForPermissions(HostPermissions(screenRecording: .missing, accessibility: true), on: host)
    capture.check = checking.start
    access.onRequest = { [weak access] _ in
        access?.screenRecordingGranted = true
        regranted = true
    }
    host.requestPermission(.screenRecording)
    let newProbe = try #require(await probes.next())
    #expect(host.permissions.screenRecording == .checking)
    // Let the transient error outlast a probe already racing with session preparation.
    var failNextProbe = true
    capture.check = {
        if failNextProbe {
            failNextProbe = false
            throw ProbeFailure.transient
        }
        currentGrantVerified = true
    }
    checking.finish(newProbe, error: ProbeFailure.transient)
    preparing.finish(preparation)

    try await waitFor { connection.sent.count >= 2 }
    try #require(connection.sent.dropFirst().first == offer)
    #expect(verifiedAtOffer)
    #expect(host.permissions.screenRecording == .available)
    try capture.expectFrameDelivered(to: peer.video)

    let answer = SignalingMessage(.answer(sessionID: "regranted", sdp: "remote-answer"))
    connection.incoming.continuation.yield(answer)
    try await waitFor { peer.steps.contains("remote-answer") }
    #expect(peer.steps == ["remote-answer"])
    peer.onInput?(.message(InputMessage(1, .move(.zero))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])

    connection.incoming.continuation.finish()
    try await signaling.value
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        offer.payload,
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingDeliversSessionEndWhilePermissionCheckIsPending() async throws {
    let checks = SuspendedAdapterCalls()
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let capture = Capture()
    capture.check = checks.start
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        checks.finishPending()
    }
    var starts = checks.started.stream.makeAsyncIterator()
    access.screenRecordingGranted = true
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    _ = try #require(await starts.next())
    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))

    try await waitFor { connection.delivered.count >= 2 }
    try #require(connection.delivered.count == 2)
    access.accessibilityGranted = false
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    try await waitFor { connection.sent.count >= 2 }
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        .sessionEnded(sessionID: "second", reason: .hostAccessibilityMissing),
    ])
    #expect(capture.startCount == 0)
    connection.incoming.continuation.finish()
    try await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingAcceptsNextRequestWhileRejectionSendCompletes() async throws {
    let sending = SuspendedAdapterCalls()
    let connection = HostSignalingConnection()
    connection.beforeReturningFromSend = { message in
        if case .sessionEnded(sessionID: "first", reason: _) = message.payload { try await sending.start() }
    }
    let access = PermissionAccess(screenRecording: false, accessibility: true)
    let host = HostSessionEngine(capture: Capture(), access: access, makePeer: { _, _ in OfferPeer() },
                                 send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        sending.finishPending()
    }
    var sends = sending.started.stream.makeAsyncIterator()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let first = try #require(await sends.next())
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    try await waitFor { connection.sent.count >= 3 }
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        .sessionEnded(sessionID: "first", reason: .hostScreenRecordingMissing),
        .sessionEnded(sessionID: "second", reason: .hostScreenRecordingMissing),
    ])
    sending.finish(first)
    connection.incoming.continuation.finish()
    try await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingDoesNotSendBufferedICEAfterSessionEndsDuringOfferSend() async throws {
    let sending = SuspendedAdapterCalls()
    let connection = HostSignalingConnection()
    connection.beforeReturningFromSend = { message in
        if case .offer(sessionID: "first", sdp: _) = message.payload { try await sending.start() }
    }
    let candidate = ICECandidate(candidate: "local", sdpMid: "0", sdpMLineIndex: 0)
    let makePeer = {
        OfferPeer(localCandidates: AsyncStream { output in
            output.yield(candidate)
            output.finish()
        })
    }
    let firstPeer = makePeer()
    let secondPeer = makePeer()
    var peers = [firstPeer, secondPeer].makeIterator()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in
        let peer = peers.next()
        return try #require(peer)
    }, send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        sending.finishPending()
    }
    var sends = sending.started.stream.makeAsyncIterator()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let offerWrite = try #require(await sends.next())
    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))

    try await waitFor { firstPeer.closed }
    try #require(firstPeer.closed)
    sending.finish(offerWrite)
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))

    let nextCandidate = SignalingMessage(.iceCandidate(sessionID: "second", candidate: candidate))
    try await waitFor { connection.sent.contains(nextCandidate) }
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        .offer(sessionID: "first", sdp: "local-offer"),
        .offer(sessionID: "second", sdp: "local-offer"),
        nextCandidate.payload,
    ])
    connection.incoming.continuation.finish()
    try await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingStopsSendingICEWhileCaptureIsClosing() async throws {
    let stopping = SuspendedAdapterCalls()
    var pauseFirstStop = true
    let capture = Capture {
        guard pauseFirstStop else { return }
        pauseFirstStop = false
        try? await stopping.start()
    }
    let candidates = AsyncStream.makeStream(of: ICECandidate.self)
    let peer = OfferPeer(localCandidates: candidates.stream)
    let first = ICECandidate(candidate: "first", sdpMid: "0", sdpMLineIndex: 0)
    let late = ICECandidate(candidate: "late", sdpMid: "0", sdpMLineIndex: 0)
    let next = ICECandidate(candidate: "next", sdpMid: "0", sdpMLineIndex: 0)
    let nextPeer = OfferPeer(localCandidates: AsyncStream { output in
        output.yield(next)
        output.finish()
    })
    var peers = [peer, nextPeer].makeIterator()
    let firstICE = SignalingMessage(.iceCandidate(sessionID: "closing", candidate: first))
    let lateICE = SignalingMessage(.iceCandidate(sessionID: "closing", candidate: late))
    let nextICE = SignalingMessage(.iceCandidate(sessionID: "next", candidate: next))
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in
        let peer = peers.next()
        return try #require(peer)
    }, send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        candidates.continuation.finish()
        stopping.finishPending()
    }
    var stops = stopping.started.stream.makeAsyncIterator()
    candidates.continuation.yield(first)
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "closing", iceServers: [])))
    try await waitFor { connection.sent.contains(firstICE) }
    try #require(connection.sent.contains(firstICE))
    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "closing", reason: .controllerDisconnected)))

    let stop = try #require(await stops.next())
    candidates.continuation.yield(late)
    // Give a late candidate time to reach signaling while capture cleanup is still held open.
    try await waitFor { connection.sent.contains(lateICE) }
    stopping.finish(stop)

    try await waitFor { peer.closed }
    try #require(peer.closed)
    candidates.continuation.yield(late)
    candidates.continuation.finish()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    try await waitFor { connection.sent.contains(nextICE) }
    connection.incoming.continuation.finish()
    try await signaling.value
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        .offer(sessionID: "closing", sdp: "local-offer"),
        firstICE.payload,
        .offer(sessionID: "next", sdp: "local-offer"),
        nextICE.payload,
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingSkipsPermissionRejectionWhenTheSessionEndsDuringCleanup() async throws {
    let stopping = SuspendedAdapterCalls()
    let receivingEnd = AsyncStream.makeStream(of: Void.self)
    let capture = Capture { try? await stopping.start() }
    capture.startError = DisplayCaptureError.screenRecordingDenied
    let connection = HostSignalingConnection()
    connection.beforeReceiving = { message in
        if case .sessionEnded(sessionID: "first", reason: _) = message.payload { receivingEnd.continuation.yield() }
    }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() },
                                 send: connection.send)
    let signaling = Task {
        try await host.runSignaling(on: connection, name: "Mac mini", installationID: "host")
    }
    defer {
        signaling.cancel()
        connection.incoming.continuation.finish()
        stopping.finishPending()
    }
    var stops = stopping.started.stream.makeAsyncIterator()
    var end = receivingEnd.stream.makeAsyncIterator()
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    let stop = try #require(await stops.next())
    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    _ = try #require(await end.next())
    stopping.finish(stop)
    connection.incoming.continuation.yield(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))

    let rejection = SignalingMessage(.sessionEnded(sessionID: "next", reason: .hostScreenRecordingMissing))
    try await waitFor { connection.sent.contains(rejection) }
    #expect(connection.sent.map(\.payload) == [
        .registerHost(name: "Mac mini", installationID: "host"),
        rejection.payload,
    ])
    connection.incoming.continuation.finish()
    try await signaling.value
}

@MainActor private final class HostSignalingConnection: SignalingConnection {
    let incoming = AsyncStream.makeStream(of: SignalingMessage.self)
    private(set) var delivered: [SignalingMessage] = []
    private(set) var sent: [SignalingMessage] = []
    var beforeReturningFromSend: @MainActor (SignalingMessage) async throws -> Void = { _ in }
    var beforeReceiving: @MainActor (SignalingMessage) -> Void = { _ in }
    var afterReceiving: @MainActor () throws -> Void = {}
    var beforeClosing: @MainActor () async -> Void = {}
    var beforePong: @MainActor () async throws -> Void = {}

    func ping() async throws { try await beforePong() }

    func send(_ message: SignalingMessage) async throws {
        sent.append(message)
        try await beforeReturningFromSend(message)
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage _: SignalingMessage?) async {
        await beforeClosing()
        incoming.continuation.finish()
    }

    func abort() { incoming.continuation.finish() }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await register()
        for await message in incoming.stream {
            beforeReceiving(message)
            try await receive(message)
            delivered.append(message)
        }
        try afterReceiving()
    }
}

@MainActor private func waitForPermissions(_ expected: HostPermissions, on host: HostSessionEngine) async throws {
    try await waitFor { host.permissions == expected }
    try #require(host.permissions == expected)
}

@MainActor func waitFor(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
}

@MainActor private final class SuspendedAdapterCalls {
    let started = AsyncStream.makeStream(of: Int.self)
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Void, any Error>] = [:]

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let id = nextID
            nextID += 1
            pending[id] = continuation
            started.continuation.yield(id)
        }
    }

    func finish(_ id: Int, error: (any Error)? = nil) {
        let continuation = pending.removeValue(forKey: id)
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    func finishPending() {
        for id in Array(pending.keys) { finish(id, error: CancellationError()) }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostShowsSelectedPathAndStopsCaptureBeforeEndNotificationCompletes() async throws {
    let capture = Capture()
    let peer = OfferPeer()
    let gate = AsyncStream.makeStream(of: Void.self)
    let offered = AsyncStream.makeStream(of: Void.self)
    let notifying = AsyncStream.makeStream(of: Void.self)
    defer { gate.continuation.finish() }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }) { message in
        if message.kind == .offer { offered.continuation.yield() }
        if case .sessionEnded(_, let reason) = message.payload {
            #expect(reason == .peerEnded)
            notifying.continuation.yield()
            for await _ in gate.stream { break }
        }
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    #expect(host.state == .connecting)
    var offers = offered.stream.makeAsyncIterator()
    _ = await offers.next()
    #expect(capture.sink != nil)
    #expect(host.controllerName == "工作电脑")
    await peer.onPathChange?(.direct)
    peer.onInput?(.opened)
    #expect(host.state == .direct)
    let end = Task { await host.disconnect() }
    var notifications = notifying.stream.makeAsyncIterator()
    _ = await notifications.next()
    #expect(capture.sink == nil)
    gate.continuation.finish()
    await end.value
    #expect(host.state == .disconnected(.peerEnded))
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostPreservesCaptureAndHandlesExplicitEndDuringSignalingRecovery(endsWhileOffline: Bool) async throws {
    let original = HostSignalingConnection()
    let restored = HostSignalingConnection()
    var sockets = [original, restored].makeIterator()
    let retry = AsyncStream<Void>.makeStream()
    var retries: [Duration] = []
    let signaling = HostSignaling(sleep: { delay in
        retries.append(delay)
        var waiting = retry.stream.makeAsyncIterator()
        _ = await waiting.next()
    })
    let peer = OfferPeer()
    let capture = Capture()
    var keys: [Bool] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        injectKey: { keys.append($0.isDown); return true },
        makePeer: { _, _ in peer }, send: signaling.send
    )
    defer {
        retry.continuation.finish()
        original.incoming.continuation.finish()
        restored.incoming.continuation.finish()
    }
    signaling.connect(engine: host, name: "mini", installationID: "host-1") { sockets.next() }
    original.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor { original.sent.last?.kind == .offer }
    let probe = SignalingMessage(.inputChannelProbe(sessionID: "original"))
    original.incoming.continuation.yield(probe)
    try await waitFor { original.sent.last == SignalingMessage(.inputChannelReady(sessionID: "original", open: false)) }
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.incoming.continuation.yield(probe)
    try await waitFor { original.sent.last == SignalingMessage(.inputChannelReady(sessionID: "original")) }
    original.incoming.continuation.finish()

    try await waitFor { !retries.isEmpty }
    #expect(retries == [.seconds(1)])
    #expect(host.state == .direct)
    try capture.expectFrameDelivered(to: peer.video)
    #expect(capture.startCount == 1)
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    try await waitFor { keys == [true] }
    if endsWhileOffline { await host.disconnect() }

    retry.continuation.yield(())
    try await waitFor { restored.sent.first?.kind == .registerHost }
    let recovery = try #require(restored.sent.first?.sessionResume)
    #expect(recovery.sessionID == "original")
    #expect(recovery.peerInstallationID == "controller-1")
    if endsWhileOffline {
        #expect(recovery.endReason == .peerEnded)
    } else {
        #expect(recovery.elapsedSeconds != nil)
        restored.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "original", reason: .peerEnded)))
    }
    try await waitFor { host.state == .disconnected(.peerEnded) && capture.sink == nil && keys == [true, false] }
    await signaling.shutdown(engine: host)
}

private enum HostRemovalOrder: CaseIterable { case removalFirst, inputClosesFirst, peerFailsFirst }

@Test(.timeLimit(.minutes(1)), arguments: HostRemovalOrder.allCases)
@MainActor private func removingTheHostReleasesInputAndClosesItsPeer(order: HostRemovalOrder) async throws {
    let socket = HostSignalingConnection()
    let peer = OfferPeer()
    let capture = Capture()
    var keys: [Bool] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        injectKey: { keys.append($0.isDown); return true },
        makePeer: { _, _ in peer }, send: socket.send
    )
    let connection = Task {
        try await host.runSignaling(on: socket, name: "mini", installationID: "host-1")
    }
    defer { socket.incoming.continuation.finish() }
    socket.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "removed", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor { socket.sent.last?.kind == .offer }
    try #require(socket.sent.last?.kind == .offer)
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    try await waitFor { keys == [true] }
    try #require(keys == [true])

    switch order {
    case .removalFirst: break
    case .inputClosesFirst: peer.onInput?(.closed)
    case .peerFailsFirst: await peer.onPathChange?(.failed)
    }
    socket.afterReceiving = { throw SignalingExit.deviceRemoved }
    socket.incoming.continuation.finish()
    await #expect(throws: SignalingExit.deviceRemoved) { try await connection.value }
    try await waitFor { peer.closed && capture.sink == nil && keys == [true, false] }
    #expect(peer.closed && capture.sink == nil && keys == [true, false])
    #expect(host.state == .disconnected(.hostDisconnected))
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostRecognizesEndDeliveredAfterInputAndSignalingClose(replacementStartsFirst: Bool) async throws {
    let original = HostSignalingConnection()
    let restored = HostSignalingConnection()
    var sockets = [original, restored].makeIterator()
    let retry = AsyncStream<Void>.makeStream()
    let signaling = HostSignaling(sleep: { _ in
        var waiting = retry.stream.makeAsyncIterator()
        _ = await waiting.next()
    })
    let peer = OfferPeer()
    let replacement = OfferPeer()
    var peers = [peer, replacement].makeIterator()
    let capture = Capture()
    var keys: [Bool] = []
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        injectKey: { keys.append($0.isDown); return true },
        logSessionEnd: { logs.append($0) },
        makePeer: { _, _ in
            let next = peers.next()
            return try #require(next)
        }, send: signaling.send
    )
    defer {
        retry.continuation.finish()
        original.incoming.continuation.finish()
        restored.incoming.continuation.finish()
    }
    signaling.connect(engine: host, name: "mini", installationID: "host-1") { sockets.next() }
    original.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor { original.sent.last?.kind == .offer }
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    try await waitFor { keys == [true] }

    peer.onInput?(.closed)
    try await waitFor { keys == [true, false] }
    try #require(keys == [true, false])
    original.incoming.continuation.finish()
    try await waitFor { host.state == .disconnected(.networkInterrupted) && capture.sink == nil }
    #expect(capture.sink == nil)

    retry.continuation.yield(())
    try await waitFor { restored.sent.first?.kind == .registerHost }
    #expect(restored.sent.first?.sessionResume == SessionResume())
    let otherEnd = SignalingMessage(.sessionEnded(sessionID: "unrelated", reason: .peerEnded))
    restored.incoming.continuation.yield(otherEnd)
    try await waitFor { restored.delivered.contains(otherEnd) }
    #expect(host.state == .disconnected(.networkInterrupted))
    if replacementStartsFirst {
        restored.incoming.continuation.yield(SignalingMessage(.sessionStarted(
            sessionID: "replacement", iceServers: [], controllerInstallationID: "controller-2"
        )))
        try await waitFor { restored.sent.last?.kind == .offer }
        replacement.onInput?(.opened)
        await replacement.onPathChange?(.direct)
    }

    let end = SignalingMessage(.sessionEnded(sessionID: "original", reason: .peerEnded))
    restored.incoming.continuation.yield(end)
    restored.incoming.continuation.yield(end)
    try await waitFor { restored.delivered.filter { $0 == end }.count == 2 }
    try #require(restored.delivered.filter { $0 == end }.count == 2)
    if replacementStartsFirst {
        #expect(host.state == .direct)
        #expect(capture.sink != nil)
        #expect(logs.isEmpty)
    } else {
        #expect(host.state == .disconnected(.peerEnded))
        #expect(host.menuIcon == .idle)
        #expect(!host.canDisconnectSession)
        #expect(logs == ["Input channel end classification=normal reason=peerEnded"])
    }
    #expect(keys == [true, false])
    await signaling.shutdown(engine: host)
}

@Test(.timeLimit(.minutes(1)))
@MainActor func hostEndsTheSessionWhenTheControllerEndsItOverInputWhileSignalingIsDown() async throws {
    let original = HostSignalingConnection()
    let restored = HostSignalingConnection()
    var sockets = [original, restored].makeIterator()
    let retry = AsyncStream<Void>.makeStream()
    var retries = 0
    let signaling = HostSignaling(sleep: { _ in
        retries += 1
        var waiting = retry.stream.makeAsyncIterator()
        _ = await waiting.next()
    })
    let peer = OfferPeer()
    let replacement = OfferPeer()
    var peers = [peer, replacement].makeIterator()
    let capture = Capture()
    var keys: [Bool] = []
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        injectKey: { keys.append($0.isDown); return true },
        logSessionEnd: { logs.append($0) },
        makePeer: { _, _ in
            let next = peers.next()
            return try #require(next)
        }, send: signaling.send
    )
    defer {
        retry.continuation.finish()
        original.incoming.continuation.finish()
        restored.incoming.continuation.finish()
    }
    signaling.connect(engine: host, name: "mini", installationID: "host-1") { sockets.next() }
    original.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor { original.sent.last?.kind == .offer }
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    try await waitFor { keys == [true] }
    original.incoming.continuation.finish()
    try await waitFor { retries == 1 }
    try #require(host.state == .direct)
    let originalInput = try #require(peer.onInput)

    originalInput(.sessionEnded(nil))
    try await waitFor { keys == [true, false] && capture.sink == nil }
    #expect(keys == [true, false])
    #expect(capture.sink == nil)
    #expect(peer.closed)
    #expect(host.state == .disconnected(.peerEnded))
    #expect(host.menuIcon == .idle)
    let normalEnd = ["Input channel end classification=normal reason=peerEnded"]
    #expect(logs == normalEnd)
    originalInput(.sessionEnded(nil))
    #expect(logs == normalEnd)

    // The Go service hears about the end once signaling recovers; its own late copy changes nothing.
    retry.continuation.yield(())
    try await waitFor { restored.sent.first?.kind == .registerHost }
    #expect(restored.sent.first?.sessionResume == SessionResume(
        sessionID: "original", peerInstallationID: "controller-1", endReason: .peerEnded
    ))
    let lateEnd = SignalingMessage(.sessionEnded(sessionID: "original", reason: .peerEnded))
    restored.incoming.continuation.yield(lateEnd)
    try await waitFor { restored.delivered.contains(lateEnd) }
    #expect(host.state == .disconnected(.peerEnded))
    #expect(logs == normalEnd)

    restored.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "next", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor { restored.sent.last?.kind == .offer }
    replacement.onInput?(.opened)
    await replacement.onPathChange?(.direct)
    originalInput(.sessionEnded(nil))
    #expect(host.state == .direct)
    #expect(capture.sink != nil)
    #expect(!replacement.closed)
    #expect(logs == normalEnd)
    await signaling.shutdown(engine: host)
}

private enum HostEndWhileSignalingIsDown: CaseIterable {
    case disconnectFromMenu, signOut, quit, installUpdate, controllerEnded, inputCloses
}

@Test(.timeLimit(.minutes(1)), arguments: HostEndWhileSignalingIsDown.allCases)
@MainActor private func hostTellsTheControllerOverInputOnlyWhenItEndsTheSessionItself(
    end: HostEndWhileSignalingIsDown
) async throws {
    let original = HostSignalingConnection()
    var sockets = [original].makeIterator()
    let retry = AsyncStream<Void>.makeStream()
    var retries = 0
    let signaling = HostSignaling(sleep: { _ in
        retries += 1
        var waiting = retry.stream.makeAsyncIterator()
        _ = await waiting.next()
    })
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: signaling.send
    )
    defer {
        retry.continuation.finish()
        original.incoming.continuation.finish()
    }
    signaling.connect(engine: host, name: "mini", installationID: "host-1") { sockets.next() }
    original.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    try await waitFor(timeout: .seconds(15)) { original.sent.last?.kind == .offer }
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    original.incoming.continuation.finish()
    try await waitFor(timeout: .seconds(15)) { retries == 1 }
    try #require(host.state == .direct)

    // The fake drops a notice sent after the peer closed.
    switch end {
    case .disconnectFromMenu: host.disconnectFromMenu(installationID: "controller-1")
    case .signOut: await signaling.signOut(engine: host)
    case .quit: await signaling.shutdown(engine: host)
    case .installUpdate: await host.endForUpdate()?.value
    case .controllerEnded: peer.onInput?(.sessionEnded(nil))
    case .inputCloses:
        peer.onInput?(.closed)
        await host.close()
    }

    try await waitFor(timeout: .seconds(15)) { peer.closed }
    try #require(peer.closed)
    switch end {
    case .disconnectFromMenu:
        #expect(peer.sessionEndsSent == [.peerEnded])
        #expect(host.state == .disconnected(.peerEnded))
    case .signOut, .quit:
        #expect(peer.sessionEndsSent == [.hostDisconnected])
        #expect(host.state == .disconnected(.hostDisconnected))
    case .installUpdate:
        #expect(peer.sessionEndsSent == [.hostUpdating])
        #expect(host.state == .disconnected(.hostUpdating))
    case .controllerEnded:
        #expect(peer.sessionEndsSent.isEmpty)
        #expect(host.state == .disconnected(.peerEnded))
    case .inputCloses:
        #expect(peer.sessionEndsSent.isEmpty)
        #expect(host.state == .disconnected(.networkInterrupted))
    }
    await signaling.shutdown(engine: host)
    #expect(peer.sessionEndsSent.count <= 1)
}

private enum GoServiceOutageOutcome: CaseIterable {
    case shortOutage, recovers, timesOut, timesOutWhileReregistering, relaunchesBeforeReporting
}

@Test(.timeLimit(.minutes(1)), arguments: GoServiceOutageOutcome.allCases)
@MainActor private func hostBoundsAnOutageUntilGoServiceConfirmsRegistration(outcome: GoServiceOutageOutcome) async throws {
    let first = HostSignalingConnection()
    let retry = HostSignalingConnection()
    let restored = HostSignalingConnection()
    let reply = AsyncStream.makeStream(of: Void.self)
    retry.beforePong = {
        var waiting = reply.stream.makeAsyncIterator()
        guard await waiting.next() != nil else { throw CancellationError() }
    }
    let retries = AsyncStream.makeStream(of: Void.self)
    var attempts = 0
    let signaling = HostSignaling(sleep: { _ in
        var waiting = retries.stream.makeAsyncIterator()
        guard await waiting.next() != nil else { throw CancellationError() }
    })
    let peer = OfferPeer()
    let capture = Capture()
    let clock = ManualClock()
    let firstLoss = clock.now
    let reportDirectory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let reportFile = reportDirectory.appending(path: "Timeout.json")
    defer { try? FileManager.default.removeItem(at: reportDirectory) }
    var pressed: [Bool] = []
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(),
        injectKey: { pressed.append($0.isDown); return true },
        now: { clock.now }, timeoutReportFile: reportFile, makePeer: { _, _ in peer }, send: signaling.send
    )
    var timers: [(deadline: ContinuousClock.Instant, wake: AsyncStream<Void>.Continuation)] = []
    host.sleepUntilGoServiceOutageDeadline = { deadline in
        let timer = AsyncStream.makeStream(of: Void.self)
        timers.append((deadline, timer.continuation))
        var waiting = timer.stream.makeAsyncIterator()
        _ = await waiting.next()
    }
    defer {
        first.abort()
        retry.abort()
        restored.abort()
        reply.continuation.finish()
        retries.continuation.finish()
        for timer in timers { timer.wake.finish() }
    }
    signaling.connect(engine: host, name: "Mac mini", installationID: "host") {
        attempts += 1
        return [first, retry, restored][min(attempts - 1, 2)]
    }
    first.incoming.continuation.yield(goSessionStart("original"))
    try await waitUntil { first.sent.contains { $0.kind == .offer } }
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    peer.onInput?(.message(InputMessage(1, .keyDown("MetaLeft"))))
    try await waitUntil { pressed == [true] }

    first.abort()
    try await waitUntil { timers.count == 1 }
    try #require(timers.map(\.deadline) == [firstLoss + .seconds(300)])
    clock.now += .seconds(299)
    #expect(peer.goServiceWarnings.isEmpty)
    if outcome == .shortOutage {
        retries.continuation.yield(())
        reply.continuation.yield(())
        retry.incoming.continuation.yield(SignalingMessage(.shareCodeState(codeID: nil, failed: true)))
        try await waitUntil { signaling.shareCode.failed }
        clock.now += .seconds(1)
        timers[0].wake.yield(())
        #expect(host.state == .direct)
        #expect(peer.goServiceWarnings.isEmpty)
        await signaling.shutdown(engine: host)
        return
    }
    clock.now += .seconds(1)
    timers[0].wake.yield(())
    try await waitUntil { timers.count == 2 }
    #expect(peer.goServiceWarnings == [true])
    #expect(timers[1].deadline == firstLoss + .seconds(600))
    clock.now += .seconds(299)
    retries.continuation.yield(())
    try await waitUntil { !retry.sent.isEmpty }
    #expect(host.state == .direct)
    #expect(!peer.closed)

    if outcome == .recovers {
        peer.hasInputBufferCapacity = false
        reply.continuation.yield(())
        retry.incoming.continuation.yield(SignalingMessage(.shareCodeState(codeID: nil, failed: true)))
        try await waitUntil { signaling.shareCode.failed }
        #expect(peer.goServiceWarnings == [true])
        peer.hasInputBufferCapacity = true
        try await waitUntil { peer.goServiceWarnings == [true, false] }
        clock.now += .seconds(1)
        timers[1].wake.yield(())
        #expect(host.state == .direct)
        #expect(pressed == [true])
        retry.abort()
        try await waitUntil { timers.count == 3 }
        #expect(timers.last?.deadline == firstLoss + .seconds(900))
        #expect(host.state == .direct)
    } else {
        if outcome != .timesOutWhileReregistering {
            retry.abort()
            try await waitUntil {
                if case .reconnecting = signaling.connectionState { return true }
                return false
            }
        }
        #expect(timers.map(\.deadline) == [firstLoss + .seconds(300), firstLoss + .seconds(600)])
        clock.now += .seconds(1)
        timers[1].wake.yield(())
        try await waitUntil { !peer.sessionEndsSent.isEmpty && pressed == [true, false] && capture.sink == nil }
        #expect(!peer.closed)
        if outcome != .relaunchesBeforeReporting { peer.onInput?(.closed) }
        try await waitFor(timeout: .seconds(10)) { peer.closed }
        try #require(peer.closed)
        #expect(host.menuStatus(goService: signaling.connectionState).session.detail
                == "已断开（主机连续 10 分钟连不上 Go 服务）")
        #expect(peer.sessionEndsSent.map(\.rawValue) == ["hostGoServiceTimeout"])
        if outcome == .relaunchesBeforeReporting {
            await signaling.shutdown(engine: host)
            let relaunchedSignaling = HostSignaling()
            let relaunchedCapture = Capture()
            let relaunchedHost = HostSessionEngine(
                makeCapture: { relaunchedCapture }, permissionProbe: relaunchedCapture,
                access: grantedHostPermissions(), timeoutReportFile: reportFile,
                makePeer: { _, _ in OfferPeer() }, send: relaunchedSignaling.send
            )
            let registrationPong = AsyncStream.makeStream(of: Void.self)
            restored.beforePong = { registrationPong.continuation.yield(()) }
            relaunchedSignaling.connect(engine: relaunchedHost, name: "Mac mini", installationID: "host") { restored }
            var pongs = registrationPong.stream.makeAsyncIterator()
            _ = await pongs.next()
            #expect(restored.sent.first?.sessionResume?.endReason == .hostGoServiceTimeout)
            restored.incoming.continuation.yield(SignalingMessage(.shareCodeState(codeID: nil, failed: true)))
            try await waitUntil { relaunchedSignaling.shareCode.failed }
            #expect(FileManager.default.fileExists(atPath: reportFile.path))
            restored.incoming.continuation.yield(SignalingMessage(.sessionEnded(
                sessionID: "original", reason: .hostGoServiceTimeout
            )))
            try await waitUntil { !FileManager.default.fileExists(atPath: reportFile.path) }
            await relaunchedSignaling.shutdown(engine: relaunchedHost)
            return
        }
        if outcome == .timesOutWhileReregistering {
            try await waitUntil {
                if case .reconnecting = signaling.connectionState { return true }
                return false
            }
            #expect(!retry.sent.contains { $0.kind == .sessionEnded })
        }
        retries.continuation.yield(())
        try await waitUntil { !restored.sent.isEmpty }
        #expect(restored.sent.first?.sessionResume?.endReason?.rawValue == "hostGoServiceTimeout")
        // If the online update won the race with the timeout report, a retry still cannot open a session.
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: "automatic-retry", iceServers: [], controllerName: "工作电脑",
            controllerInstallationID: "controller-1", reconnecting: true
        )))
        #expect(restored.sent.contains(SignalingMessage(.sessionEnded(
            sessionID: "automatic-retry", reason: .hostGoServiceTimeout
        ))))
        #expect(host.state == .disconnected(.hostGoServiceTimeout))
    }
    await signaling.shutdown(engine: host)
}

/// DKS-595: the host that ends the session to install an update says so, over the input channel and to the Go
/// service, instead of `hostEndedSession`.
@Test(.timeLimit(.minutes(1)))
@MainActor func hostEndingTheSessionForAnUpdateSendsHostUpdating() async throws {
    let socket = HostSignalingConnection()
    let peer = OfferPeer()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer },
                                 send: socket.send)
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "s", iceServers: [], controllerInstallationID: "controller-1"
    )))
    peer.onInput?(.opened)
    await peer.selectICEPair(.host, .host)
    try #require(host.state == .direct)

    await host.endForUpdate()?.value
    #expect(peer.sessionEndsSent == [.hostUpdating])
    #expect(host.state == .disconnected(.hostUpdating))
    let end = SignalingMessage(.sessionEnded(sessionID: "s", reason: .hostUpdating))
    try await waitFor { socket.sent.contains(end) }
    #expect(!socket.sent.contains { $0.payload == .sessionEnded(sessionID: "s", reason: .hostEndedSession) })
    await host.close()
}

@Test(.timeLimit(.minutes(1)))
@MainActor func hostKeepsSharingUntilWebRTCFailsWhenInputClosesWithoutAnEndNotice() async throws {
    let socket = HostSignalingConnection()
    let peer = OfferPeer()
    let capture = Capture()
    var keys: [Bool] = []
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: capture, access: grantedHostPermissions(),
        injectKey: { keys.append($0.isDown); return true },
        logSessionEnd: { logs.append($0) },
        makePeer: { _, _ in peer }, send: socket.send
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "s", iceServers: [], controllerInstallationID: "controller-1"
    )))
    peer.onInput?(.opened)
    await peer.selectICEPair(.host, .host)
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    try await waitFor { keys == [true] }

    // A short ICE interruption keeps the session.
    peer.selectedPair = nil
    await peer.simulateICEInterruption()
    #expect(host.state == .connecting)
    await peer.selectICEPair(.host, .host)
    #expect(host.state == .direct)
    #expect(capture.sink != nil)

    // A controller that quits abnormally sends no notice: input is released, the picture stays until WebRTC fails.
    peer.onInput?(.closed)
    try await waitFor { keys == [true, false] }
    #expect(keys == [true, false])
    #expect(host.state == .inputChannelClosed(installationID: "controller-1"))
    #expect(capture.sink != nil)
    await peer.onPathChange?(.failed)
    try await waitFor { capture.sink == nil }
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(logs.isEmpty)
    await host.close()
}

@Test @MainActor func hostRetriesWithBackoffAndRegistersOnRecovery() async throws {
    let socket = RetrySocket()
    var delays = [Duration]()
    let signaling = HostSignaling(sleep: { delay in
        delays.append(delay)
        if delays.count == 4 { throw CancellationError() }
    })
    let engine = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    signaling.connect(engine: engine, name: "mini", installationID: "h") { socket }
    try await waitFor { delays.count == 4 }
    #expect(delays == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
    let registration = SignalingMessage(.registerHost(name: "mini", installationID: "h"), sessionResume: .init())
    #expect(socket.sent == [registration, registration, registration])
    #expect(engine.state == .disconnected(.networkInterrupted))
    #expect(engine.menuStatus(goService: signaling.connectionState).goService.detail == "连不上 · 网络连接已中断")
    await signaling.shutdown(engine: engine)
}

/// A registration without a credential is refused: the Go service tells the host to sign in (D-10), and the host
/// asks to sign in, once. (A host with an account that is not signed in does not register at all, DKS-510.)
@Test @MainActor func hostThatIsToldToSignInStopsRetryingAndAsksToSignIn() async throws {
    let socket = HostSignalingConnection()
    socket.incoming.continuation.finish()
    socket.afterReceiving = { throw SignalingExit.accountRequired }
    let signaling = HostSignaling()
    var signInRequests = 0
    signaling.onSignInRequired = { signInRequests += 1 }
    let engine = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                   makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    var connectionCount = 0

    signaling.connect(engine: engine, name: "mini", installationID: "h") {
        connectionCount += 1
        return connectionCount == 1 ? socket : nil
    }

    try await waitFor { signaling.connectionState == .accountRequired }
    let row = engine.menuStatus(goService: signaling.connectionState).goService
    #expect(row.detail == "未登录 · 登录…")
    #expect(row.action == .openSignIn)
    #expect(signaling.signInNotice == nil)
    #expect(signInRequests == 1)
    // A retryable initial close would start a second attempt after one second.
    try await Task.sleep(for: .seconds(2))
    #expect(connectionCount == 1)
    #expect(socket.sent.map(\.payload) == [.registerHost(name: "mini", installationID: "h")])
    #expect(socket.sent.first?.deviceCredential == nil)
}

@Test(arguments: [("0.2" as String?, "需要更新主机 · 请升级到 0.2 或更高版本"), (nil, "需要更新主机 · 请升级到最新版本")])
@MainActor func hostShowsUpgradePromptAndStopsRetrying(minimumAppVersion: String?, detail: String) async throws {
    let socket = HostSignalingConnection()
    socket.incoming.continuation.finish()
    socket.afterReceiving = { throw SignalingExit.upgradeRequired(minimumAppVersion: minimumAppVersion) }
    var delays: [Duration] = []
    let signaling = HostSignaling(sleep: { delays.append($0) })
    let engine = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                   makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    var connectionCount = 0

    signaling.connect(engine: engine, name: "mini", installationID: "h") {
        connectionCount += 1
        return socket
    }

    try await waitFor { signaling.connectionState == .upgradeRequired(minimumAppVersion: minimumAppVersion) }
    let row = engine.menuStatus(goService: signaling.connectionState).goService
    #expect(row.detail == detail)
    // Only a manual retry reconnects, for example after the owner lowers the minimum version. The row opens the host
    // window, where 「检查更新…」 comes first and 「重试」 is next to it (DKS-543).
    #expect(row.action == .openUpdate)
    await Task.yield()
    #expect(delays.isEmpty)
    #expect(connectionCount == 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostUsesTheLatestConnectAfterAnInterruptedRegistration(oldWriteSucceeds: Bool) async throws {
    let oldWrite = SuspendedAdapterCalls()
    let oldSocket = HostSignalingConnection()
    oldSocket.beforeReturningFromSend = { _ in try await oldWrite.start() }
    let latestSocket = HostSignalingConnection()
    let latestWrite = SuspendedAdapterCalls()
    latestSocket.beforeReturningFromSend = { _ in try await latestWrite.start() }
    defer {
        oldWrite.finishPending()
        latestWrite.finishPending()
        oldSocket.incoming.continuation.finish()
        latestSocket.incoming.continuation.finish()
    }
    let signaling = HostSignaling()
    let engine = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                                   makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    signaling.connect(engine: engine, name: "mini", installationID: "h") { oldSocket }
    var oldWrites = oldWrite.started.stream.makeAsyncIterator()
    let write = try #require(await oldWrites.next())

    signaling.connect(engine: engine, name: "mini", installationID: "h") {
        Issue.record("An already superseded connect must not open a connection")
        return nil
    }
    signaling.connect(engine: engine, name: "mini (renamed)", installationID: "h") { latestSocket }
    #expect(latestSocket.sent.isEmpty)
    oldWrite.finish(write, error: oldWriteSucceeds ? nil : SignalingExit.accountRequired)

    var latestWrites = latestWrite.started.stream.makeAsyncIterator()
    let current = try #require(await latestWrites.next())
    #expect(latestSocket.sent.map(\.payload) == [.registerHost(name: "mini (renamed)", installationID: "h")])
    #expect(engine.menuStatus(goService: signaling.connectionState).goService.detail == "正在连接")
    latestWrite.finish(current)
    try await waitFor { signaling.connectionState == .connected }
    #expect(engine.menuStatus(goService: signaling.connectionState).goService.detail == "已连接")
    await signaling.shutdown(engine: engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostNotifiesControllerWhileCaptureIsStopping() async throws {
    let capture = Capture()
    let release = AsyncStream.makeStream(of: Void.self)
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    defer { release.continuation.finish() }
    capture.beforeStop = {
        for await _ in release.stream { break }
    }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() }) {
        messages.continuation.yield($0)
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next()?.kind == .offer)
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    let end = Task { await host.disconnect() }
    #expect(await sent.next() == SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    #expect(capture.sink != nil)
    release.continuation.finish()
    await end.value
    #expect(capture.sink == nil)
}

@Test @MainActor func failedHostPeerCreationClearsIdentityAndNotifiesController() async throws {
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in throw CancellationError() }) { sent.append($0) }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(host.controllerName == nil)
    #expect(sent == [SignalingMessage(.sessionEnded(sessionID: "s", reason: .networkInterrupted))])
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 61])
@MainActor func manuallyDisconnectedControllerIsRefusedForTenSeconds(confirmationDelay: Int) async throws {
    let start = ContinuousClock.now
    var time = start
    var messages: [SignalingMessage] = []
    let host = HostSessionEngine(
        makeCapture: { Capture() }, permissionProbe: Capture(), access: grantedHostPermissions(),
        now: { time }, makePeer: { _, _ in OfferPeer() }, send: { messages.append($0) }
    )
    func request(_ id: String, from controller: String = "controller-1") async throws {
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: id, iceServers: [], controllerName: "MacBook", controllerInstallationID: controller
        )))
    }

    try await request("original")
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "original", reason: .networkInterrupted)))
    try #require(host.canDisconnectSession)
    let originalInstallation = try #require(host.menuDisconnectControllerInstallationID)
    #expect(originalInstallation == "controller-1")
    time = start + .seconds(confirmationDelay)
    #expect(host.canDisconnectSession == (confirmationDelay < 60))
    let confirmedAt = time
    host.disconnectFromMenu(installationID: originalInstallation)
    #expect(!host.canDisconnectSession)

    try await request("retry")
    try #require(messages.last?.payload == .sessionEnded(sessionID: "retry", reason: .hostEndedSession))
    try await request("other", from: "controller-2")
    #expect(messages.last?.payload == .offer(sessionID: "other", sdp: "local-offer"))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "other", reason: .controllerDisconnected)))
    time = confirmedAt + .seconds(10) - .milliseconds(1)
    try await request("before-expiry")
    #expect(messages.last?.payload == .sessionEnded(sessionID: "before-expiry", reason: .hostEndedSession))
    try #require(host.canDisconnectSession)
    host.disconnectFromMenu(installationID: host.menuDisconnectControllerInstallationID)
    try await request("retry-other", from: "controller-2")
    #expect(messages.last?.payload == .sessionEnded(sessionID: "retry-other", reason: .hostEndedSession))
    time = confirmedAt + .seconds(10)
    try await request("after-expiry")
    #expect(messages.last?.payload == .offer(sessionID: "after-expiry", sdp: "local-offer"))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "after-expiry", reason: .networkInterrupted)))
    time = confirmedAt + .seconds(69)
    #expect(host.canDisconnectSession)
    time = confirmedAt + .seconds(70)
    #expect(!host.canDisconnectSession)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [nil, 0, 61] as [Int?])
@MainActor func disconnectingFromInputChannelErrorPreventsAutomaticReconnect(
    secondsAfterInterruption: Int?
) async throws {
    var time = ContinuousClock.now
    let first = OfferPeer()
    var peersCreated = 0
    var messages: [SignalingMessage.Payload] = []
    let host = HostSessionEngine(
        makeCapture: { Capture() }, permissionProbe: Capture(), access: grantedHostPermissions(),
        now: { time }, makePeer: { _, _ in
            peersCreated += 1
            return peersCreated == 1 ? first : OfferPeer()
        }, send: { messages.append($0.payload) }
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    first.onInput?(.closed)
    let action = host.menuStatus(goService: .connected).session.action
    guard case let .showSessionRecovery(_, installationID?) = action else {
        Issue.record("Expected the input failure dialog to identify the controller installation")
        return
    }
    if let secondsAfterInterruption {
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "original", reason: .networkInterrupted)))
        time += .seconds(secondsAfterInterruption)
        if secondsAfterInterruption == 61 {
            #expect(!host.canDisconnectSession)
        }
    }
    await host.disconnectController(installationID: installationID)
    if secondsAfterInterruption == nil {
        #expect(messages.last == .sessionEnded(sessionID: "original", reason: .peerEnded))
    }

    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "retry", iceServers: [], controllerInstallationID: "controller-1", reconnecting: true
    )))

    #expect(messages.last == .sessionEnded(sessionID: "retry", reason: .hostEndedSession))
    #expect(peersCreated == 1)
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [(1, 0, true), (2, 0, true), (1, 62, true), (1, 62, false)])
@MainActor func inputFailureDialogDisconnectsTheSameInstallationAcrossSessions(
    replacements: Int, firstReplacementDelay: Int, reconnecting: Bool
) async throws {
    let start = ContinuousClock.now
    var time = start
    var peers: [OfferPeer] = []
    var messages: [SignalingMessage.Payload] = []
    let host = HostSessionEngine(
        makeCapture: { Capture() }, permissionProbe: Capture(), access: grantedHostPermissions(),
        now: { time }, makePeer: { _, _ in
            let peer = OfferPeer()
            peers.append(peer)
            return peer
        }, send: { messages.append($0.payload) }
    )
    func request(_ id: String, reconnecting: Bool = true) async throws {
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: id, iceServers: [], controllerInstallationID: "controller-1", reconnecting: reconnecting
        )))
    }

    try await request("original", reconnecting: false)
    peers.first?.onInput?(.closed)
    let action = host.menuStatus(goService: .connected).session.action
    guard case let .showSessionRecovery(_, installationID?) = action else {
        Issue.record("Expected the input failure dialog to offer a disconnect action")
        return
    }
    #expect(installationID == "controller-1")
    var currentID = "original"
    for index in 1...replacements {
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: currentID, reason: .networkInterrupted)))
        if index == 1 {
            // At host second 62, a controller that detected the interruption four seconds later
            // can still be inside its 60-second reconnect budget.
            time = start + .seconds(firstReplacementDelay)
            #expect(host.canDisconnectSession == (firstReplacementDelay < 60))
        }
        currentID = "replacement-\(index)"
        try await request(currentID, reconnecting: reconnecting)
        try #require(messages.last == .offer(sessionID: currentID, sdp: "local-offer"))
    }
    let replacement = try #require(peers.last)

    let confirmedAt = time
    await host.disconnectController(installationID: installationID)

    #expect(replacement.closed)
    #expect(messages.last == .sessionEnded(sessionID: currentID, reason: .peerEnded))
    time = confirmedAt + .seconds(10) - .milliseconds(1)
    try await request("retry")
    #expect(messages.last == .sessionEnded(sessionID: "retry", reason: .hostEndedSession))
    #expect(peers.count == replacements + 1)
    time = confirmedAt + .seconds(10)
    try await request("after-expiry")
    #expect(messages.last == .offer(sessionID: "after-expiry", sdp: "local-offer"))
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func disconnectLeavesAnotherInstallationOpen(fromMenu: Bool, reconnecting: Bool) async throws {
    let original = OfferPeer()
    let next = OfferPeer()
    var peers = [original, next, OfferPeer()]
    var messages: [SignalingMessage.Payload] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(),
        makePeer: { _, _ in peers.removeFirst() }, send: { messages.append($0.payload) }
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    original.onInput?(.closed)
    let action = host.menuStatus(goService: .connected).session.action
    guard case let .showSessionRecovery(_, dialogInstallationID?) = action else {
        Issue.record("Expected the input failure dialog to identify the controller installation")
        return
    }
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "original", reason: .controllerDisconnected)))
    let menuInstallationID = try #require(host.menuDisconnectControllerInstallationID)
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "next", iceServers: [], controllerInstallationID: "controller-2", reconnecting: reconnecting
    )))
    try #require(messages.last == .offer(sessionID: "next", sdp: "local-offer"))

    if fromMenu {
        host.disconnectFromMenu(installationID: menuInstallationID)
    } else {
        await host.disconnectController(installationID: dialogInstallationID)
    }

    #expect(!next.closed)
    #expect(messages.last == .offer(sessionID: "next", sdp: "local-offer"))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "next", reason: .peerEnded)))
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "retry", iceServers: [], controllerInstallationID: "controller-1", reconnecting: true
    )))
    #expect(messages.last == .sessionEnded(sessionID: "retry", reason: .hostEndedSession))
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: ["controller-1", "controller-2"])
@MainActor func freshIdleSessionDoesNotCancelOldInputRelease(nextInstallationID: String) async throws {
    let capture = Capture()
    let keyboard = RecordingKeyboardInjector()
    let original = OfferPeer()
    let other = OfferPeer()
    var peers = [original, other]
    var backgroundRetryStarted = false
    let recovery = AsyncStream.makeStream(of: Void.self)
    defer {
        keyboard.permitted = true
        recovery.continuation.finish()
    }
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(),
        injectKey: keyboard.post, sleepBeforeReleaseRetry: { phase, _ in
            if case .background = phase {
                backgroundRetryStarted = true
                var wakeup = recovery.stream.makeAsyncIterator()
                _ = await wakeup.next()
            }
        }, makePeer: { _, _ in peers.removeFirst() }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    original.onInput?(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    try #require(await echoIDs(through: 1, from: original.echoes.stream) == [1])
    keyboard.permitted = false
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "original", reason: .networkInterrupted)))
    try await waitFor { backgroundRetryStarted }
    try #require(backgroundRetryStarted)

    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "fresh", iceServers: [], controllerInstallationID: nextInstallationID
    )))
    try #require(other.onInput != nil)
    keyboard.permitted = true
    recovery.continuation.finish()
    try await waitFor(timeout: .seconds(1)) { keyboard.posted.count == 2 }
    #expect(keyboard.posted.map(\.isDown) == [true, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func replacementReleaseAllTakesOverFromBackgroundRetry() async throws {
    let capture = Capture()
    let keyboard = RecordingKeyboardInjector()
    let mouse = RecordingMouseInjector(blockedReleases: [.left])
    let original = OfferPeer()
    let replacement = OfferPeer()
    var peers = [original, replacement]
    var waitingForBackgroundRelease = false
    var cancelledBackgroundRelease = false
    let recovery = AsyncStream.makeStream(of: Void.self)
    defer {
        keyboard.permitted = true
        mouse.blockedReleases.removeAll()
        recovery.continuation.finish()
    }
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(),
        inject: mouse.post, injectKey: keyboard.post,
        sleepBeforeReleaseRetry: { phase, _ in
            if phase == .background {
                waitingForBackgroundRelease = true
                var recovery = recovery.stream.makeAsyncIterator()
                _ = await recovery.next()
                cancelledBackgroundRelease = Task.isCancelled
            }
        }, makePeer: { _, _ in peers.removeFirst() }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: "original", iceServers: [], controllerInstallationID: "controller-1"
    )))
    original.onInput?(.message(InputMessage(1, .keyDown("ShiftLeft"))))
    original.onInput?(.message(InputMessage(2, .down(.left, 1, .zero))))
    try #require(await echoIDs(through: 2, from: original.echoes.stream) == [1, 2])

    keyboard.permitted = false
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "original", reason: .networkInterrupted)))
    try await waitFor { waitingForBackgroundRelease && capture.sink == nil }
    try #require(waitingForBackgroundRelease && capture.sink == nil)
    try #require(original.closed)

    let next = Task {
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: "replacement", iceServers: [], controllerInstallationID: "controller-1", reconnecting: true
        )))
    }
    defer { next.cancel() }
    // The limit only keeps a replacement that waits for the background retry from hanging the test.
    try await waitFor { replacement.onInput != nil && cancelledBackgroundRelease }
    #expect(replacement.onInput != nil)
    #expect(cancelledBackgroundRelease)
    #expect(keyboard.posted.map(\.isDown) == [true])
    #expect(mouse.posted.map(\.kind) == [.down(.left)])

    keyboard.permitted = true
    mouse.blockedReleases.removeAll()
    if replacement.onInput == nil { recovery.continuation.finish() }
    try await next.value
    replacement.onInput?(.message(InputMessage(1, .releaseAll)))
    try #require(await echoIDs(through: 1, from: replacement.echoes.stream) == [1])
    #expect(keyboard.posted.map(\.isDown) == [true, false])
    #expect(mouse.posted.map(\.kind) == [.down(.left), .up(.left)])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func sameControllerWaitsForOldSessionCleanupBeforeStartingAgain() async throws {
    let first = Capture()
    let power = RecordingHostPower()
    let access = grantedHostPermissions()
    let keyboard = RecordingKeyboardInjector()
    let firstPeer = OfferPeer()
    let secondPeer = OfferPeer()
    var peers = [firstPeer, secondPeer]
    var captures = [first, Capture()]
    let stopping = SuspendedAdapterCalls()
    var messages: [SignalingMessage] = []
    defer { stopping.finishPending() }
    first.beforeStop = { try? await stopping.start() }
    let host = HostSessionEngine(
        makeCapture: { captures.removeFirst() }, permissionProbe: Capture(),
        power: power, access: access, injectKey: keyboard.post, makePeer: { _, _ in
            if peers.count == 1 {
                #expect(first.sink == nil)
                #expect(keyboard.posted.map(\.isDown) == [true, false])
            }
            return peers.removeFirst()
        }, send: { messages.append($0) }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [], controllerName: "MacBook", controllerInstallationID: "controller-1")))
    firstPeer.onInput?(.message(InputMessage(1, .keyDown("MetaLeft"))))
    #expect(await echoIDs(through: 1, from: firstPeer.echoes.stream) == [1])

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    var stops = stopping.started.stream.makeAsyncIterator()
    let stop = try #require(await stops.next())
    #expect(keyboard.posted.map(\.isDown) == [true, false])

    var requested = false
    access.onAccessibilityCheck = { requested = true }
    let next = Task {
        try await host.receive(SignalingMessage(.sessionStarted(
            sessionID: "second", iceServers: [], controllerName: "MacBook",
            controllerInstallationID: "controller-1", reconnecting: true
        )))
    }
    defer { next.cancel() }
    try await waitFor { requested }
    #expect(first.sink != nil)
    #expect(peers.count == 1)
    #expect(messages.map(\.payload) == [.offer(sessionID: "first", sdp: "local-offer")])
    stopping.finish(stop)
    try await next.value
    #expect(first.sink == nil)
    #expect(peers.isEmpty)
    #expect(messages.map(\.payload) == [
        .offer(sessionID: "first", sdp: "local-offer"),
        .offer(sessionID: "second", sdp: "local-offer"),
    ])
    let changes: [RecordingHostPower.Event] = [
        .preventSystemSleep, .declareUserActivity, .preventDisplaySleep, .allowDisplaySleep,
        .declareUserActivity, .preventDisplaySleep,
    ]
    #expect(power.events == changes)
    await host.close()
    #expect(power.events == changes + [.allowDisplaySleep])
}

@MainActor private final class RetrySocket: SignalingConnection {
    var attempts = 0
    var sent = [SignalingMessage]()
    func send(_ message: SignalingMessage) async throws { sent.append(message) }
    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage _: SignalingMessage?) async {}
    func abort() {}
    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        attempts += 1
        if attempts != 2 {
            try await register()
        }
        if attempts == 4 {
            try await receive(SignalingMessage(.sessionStarted(sessionID: "after-reconnect", iceServers: [])))
        }
        throw CancellationError()
    }
}

private enum StalledShutdownStep: CaseIterable {
    case none, sending, closing
}

@Test(.timeLimit(.minutes(1)), arguments: StalledShutdownStep.allCases)
@MainActor private func hostShutdownEndsSessionBeforeClosingSignaling(stall: StalledShutdownStep) async throws {
    let socket = ShutdownSocket(stall: stall)
    let signaling = HostSignaling(sleep: { _ in
        Issue.record("Host must not reconnect after shutdown")
        throw CancellationError()
    })
    let capture = Capture()
    let peer = OfferPeer()
    var posted: [PostedMouseEvent.Kind] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), inject: {
        posted.append($0.kind)
        return true
    }, makePeer: { _, _ in peer }, send: signaling.send)
    signaling.connect(engine: host, name: "mini", installationID: "h") { socket }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(4))
        socket.finish()
    }
    defer {
        watchdog.cancel()
        socket.finish()
    }
    var offers = socket.offers.stream.makeAsyncIterator()
    let offer: Void? = await offers.next()
    try #require(offer != nil)
    let deliver = try #require(peer.onInput)
    var echoes = peer.echoes.stream.makeAsyncIterator()
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    #expect(await echoes.next() == InputMessage(1, .echo))

    await signaling.shutdown(engine: host)
    await signaling.shutdown(engine: host)
    #expect(host.state == .disconnected(.hostDisconnected))
    #expect(capture.sink == nil)
    #expect(posted == [.down(.left), .up(.left)])
    #expect(socket.events == [
        .end(SignalingMessage(.sessionEnded(sessionID: "s", reason: .hostDisconnected))),
        .close(.goingAway),
    ])
    // The held operation ignores cancellation and remains held until the test releases it.
    if stall != .none { #expect(socket.isStalled) }
}

@MainActor private final class ShutdownSocket: SignalingConnection {
    enum Event: Equatable {
        case end(SignalingMessage)
        case close(NWProtocolWebSocket.CloseCode.Defined)
    }

    let offers = AsyncStream.makeStream(of: Void.self)
    private let closed = AsyncStream.makeStream(of: Void.self)
    private let stall: StalledShutdownStep
    private var resume: CheckedContinuation<Void, Never>?
    private(set) var events: [Event] = []
    var isStalled: Bool { resume != nil }

    init(stall: StalledShutdownStep) { self.stall = stall }

    func send(_ message: SignalingMessage) async throws {
        if message.kind == .offer { offers.continuation.yield() }
        if message.kind == .sessionEnded {
            events.append(.end(message))
            if stall == .sending { await withCheckedContinuation { resume = $0 } }
        }
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage _: SignalingMessage?) async {
        events.append(.close(code))
        if stall == .closing { await withCheckedContinuation { resume = $0 } }
        closed.continuation.finish()
    }

    func abort() { closed.continuation.finish() }

    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        try await receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        for await _ in closed.stream {}
    }

    func finish() {
        resume?.resume()
        resume = nil
        offers.continuation.finish()
        closed.continuation.finish()
    }
}

@Test @MainActor func hostEndsFailedPeerAndPreservesRemoteReason() async throws {
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { sent.append($0) })
    for reason in [DisconnectReason.networkInterrupted, .controllerDisconnected] {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        await peer.onPathChange?(.direct)
        if reason == .networkInterrupted {
            await peer.onPathChange?(.failed)
            #expect(sent.last == SignalingMessage(.sessionEnded(sessionID: "s", reason: reason)))
        } else {
            try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: reason)))
        }
        #expect(host.state == .disconnected(reason))
        #expect(peer.steps.last == "close")
    }
}

@Test(arguments: [false, true])
@MainActor func hostLogsGracefulControllerExitAsNormal(peerFailsBeforeSignaledEnd: Bool) async throws {
    let peer = OfferPeer()
    var logs: [String] = []
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), logSessionEnd: { logs.append($0) },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    peer.onInput?(.opened)
    await peer.onPathChange?(.direct)
    peer.onInput?(.closed)

    if peerFailsBeforeSignaledEnd { await peer.onPathChange?(.failed) }

    // The Go service reports a controller's goingAway close as controllerDisconnected.
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))

    #expect(host.state == .disconnected(.controllerDisconnected))
    #expect(host.menuIcon == .idle)
    #expect(logs == ["Input channel end classification=normal reason=controllerDisconnected"])
    await host.close()
}

@Test @MainActor func duplicateWebRTCFailuresEndHostSessionOnce() async throws {
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    let reportPath = try #require(peer.onPathChange)
    await reportPath(.direct)
    peer.onInput?(.opened)
    #expect(host.state == .direct)

    // Both the overall connection and ICE can report failure for the same peer.
    let overallFailure = Task { await reportPath(.failed) }
    await reportPath(.failed)
    await overallFailure.value
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(host.controllerName == nil)
    #expect(peer.steps.filter { $0 == "close" }.count == 1)
    #expect(sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "s", reason: .networkInterrupted)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func endingSessionWhileCaptureStartsDiscardsLateOffer() async throws {
    let capture = SuspendedCapture()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in OfferPeer() }, send: { sent.append($0) })
    let request = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    }
    var starts = capture.starting.stream.makeAsyncIterator()
    _ = await starts.next()
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    #expect(host.state == .disconnected(.controllerDisconnected))
    capture.resume?.resume()
    var stops = capture.stoppedAfterStart.stream.makeAsyncIterator()
    _ = await stops.next()
    try await request.value
    #expect(sent.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostProcessesRemoteEndWhileApplyingAnswer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let applying = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    defer { release.continuation.finish() }
    var answerReturned = false
    peer.beforeAnswer = {
        applying.continuation.yield()
        for await _ in release.stream { break }
        answerReturned = !Task.isCancelled
    }
    let host = HostSessionEngine(capture: capture, access: grantedHostPermissions(), makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let pump = Task {
        try await host.receive(SignalingMessage(.answer(sessionID: "s", sdp: "remote-answer")))
        var answers = applying.stream.makeAsyncIterator()
        _ = await answers.next()
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    }
    // A serial reader that awaits the fake must finish with the answer already returned.
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    try await pump.value
    #expect(host.state == .disconnected(.controllerDisconnected))
    #expect(peer.steps.last == "close")
    #expect(!answerReturned)
}

@MainActor private final class SuspendedCapture: DisplayCapture {
    let frameCounts = CaptureFrameCounts()
    var mainDisplay: SharedDisplayConfiguration? = Capture.initialDisplay
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    func checkScreenRecording() async throws {}
    let displayBounds: CGRect? = nil
    let starting = AsyncStream.makeStream(of: Void.self)
    let stoppedAfterStart = AsyncStream.makeStream(of: Void.self)
    var resume: CheckedContinuation<Void, Never>?
    var started = false

    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        await withCheckedContinuation {
            resume = $0
            starting.continuation.yield()
        }
        started = true
    }

    func refreshStaticFrame() {}

    func stop() async {
        if started { stoppedAfterStart.continuation.yield() }
    }
}

@MainActor private final class FakeCursorSource: CursorSource {
    var sample: ((CursorShape) async -> Void)?
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

@Test @MainActor func hostSendsEachImageOncePerSession() async throws {
    let peer = OfferPeer()
    let source = FakeCursorSource()
    let host = HostSessionEngine(capture: Capture(), access: grantedHostPermissions(), cursorSource: source, makePeer: { _, _ in peer }, send: { _ in })
    let bitmap = Data([1, 2, 3])
    let arrow = CursorShape(hash: "arrow", hotSpotX: 4, hotSpotY: 9, image: bitmap)
    let text = CursorShape(hash: "text", hotSpotX: 3, hotSpotY: 1, image: Data([8]))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "one", iceServers: [])))
    peer.acceptsCursor = false
    await source.sample?(arrow)
    peer.acceptsCursor = true
    for shape in [arrow, arrow, text, arrow] { await source.sample?(shape) }
    await source.sample?(CursorShape(hash: "arrow", hotSpotX: 5, hotSpotY: 2, image: bitmap))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "one", reason: .controllerDisconnected)))
    #expect(source.sample == nil)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "two", iceServers: [])))
    await source.sample?(arrow)
    #expect(peer.shapes.map(\.hash) == ["arrow", "text", "arrow", "arrow", "arrow"])
    #expect(peer.shapes.map(\.hotSpotX) == [4, 3, 4, 5, 4])
    #expect(peer.shapes.map(\.hotSpotY) == [9, 1, 9, 2, 9])
    #expect(peer.shapes.map(\.image) == [bitmap, Data([8]), nil, nil, bitmap])
    await host.close()
}

@Test @MainActor func retinaCursorRetainsPointSizeAndPixelDetail() throws {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 256, bitsPerPixel: 32
    ))
    let image = NSImage(size: NSSize(width: 32, height: 32))
    image.addRepresentation(bitmap)
    let shape = try #require(SystemCursorSource.encode(image, hotSpot: NSPoint(x: 24, y: 24)))
    let bytes = try #require(shape.image)
    let decoded = try #require(NSImage(data: bytes))
    #expect(decoded.size == NSSize(width: 32, height: 32))
    #expect(decoded.representations.first?.pixelsWide == 64)
    #expect(shape.hotSpotX == 24 && shape.hotSpotY == 24)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostPermissionRejectionLeavesSignalingOnlineForTheNextSession() async throws {
    let socket = HostSignalingConnection()
    let signaling = HostSignaling(sleep: { _ in
        Issue.record("Permission rejection must not restart host signaling")
        throw CancellationError()
    })
    let access = PermissionAccess(screenRecording: true, accessibility: false)
    let host = HostSessionEngine(capture: Capture(), access: access,
                                 makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    var connectionCount = 0
    signaling.connect(engine: host, name: "mini", installationID: "h") {
        connectionCount += 1
        return connectionCount == 1 ? socket : nil
    }
    defer { socket.incoming.continuation.finish() }
    socket.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "rejected", iceServers: [], controllerName: "工作电脑"
    )))
    let rejection = SignalingMessage(.sessionEnded(sessionID: "rejected", reason: .hostAccessibilityMissing))
    try await waitFor { socket.sent.contains(rejection) }
    try #require(socket.sent.contains(rejection))
    #expect(host.state == .disconnected(.hostAccessibilityMissing))
    #expect(host.state.label == "已断开（主机缺少辅助功能权限）")
    #expect(host.controllerName == nil)

    access.accessibilityGranted = true
    socket.incoming.continuation.yield(SignalingMessage(.sessionStarted(
        sessionID: "next", iceServers: [], controllerName: "工作电脑"
    )))
    let offer = SignalingMessage(.offer(sessionID: "next", sdp: "local-offer"))
    try await waitFor { socket.sent.contains(offer) }
    #expect(socket.sent == [HostSignaling.registration(name: "mini", installationID: "h"), rejection, offer])
    #expect(connectionCount == 1)
    #expect(host.state == .connecting)
    #expect(host.controllerName == "工作电脑")
    await signaling.shutdown(engine: host)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostRejectsSessionWhenAccessibilityIsRevokedDuringCaptureCleanup() async throws {
    let stopping = SuspendedAdapterCalls()
    let capture = Capture { try? await stopping.start() }
    let access = grantedHostPermissions()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, access: access, makePeer: { _, _ in OfferPeer() },
                                 send: { sent.append($0) })
    defer { stopping.finishPending() }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    var stops = stopping.started.stream.makeAsyncIterator()
    let stop = try #require(await stops.next())
    capture.beforeStop = nil
    let startsBeforeRevocation = capture.startCount

    var checkedDuringCleanup = false
    access.onAccessibilityCheck = { checkedDuringCleanup = true }
    let next = Task {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    }
    defer { next.cancel() }
    // Let an early permission check sample the old grant. A check may also wait for cleanup.
    try await waitFor { checkedDuringCleanup }
    access.accessibilityGranted = false
    stopping.finish(stop)
    try await next.value

    #expect(capture.startCount == startsBeforeRevocation, "The denied session must not start capture")
    #expect(host.state == .disconnected(.hostAccessibilityMissing))
    #expect(sent.map(\.payload) == [
        .offer(sessionID: "first", sdp: "local-offer"),
        .sessionEnded(sessionID: "next", reason: .hostAccessibilityMissing),
    ])
}

// MARK: - Account sign-in (DKS-263)

/// The keychain stand-in: one credential, shared by "launches" of the host in a test.
private final class MemoryCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?
    /// Simulates a keychain that cannot be read at launch (for example before the first unlock).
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

private struct FakeAccountService: AccountService {
    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        guard device.role == .host, device.installationID == "host-1" else { throw .invalidDevice }
        return SignedInAccount(account: Account(id: "ACCOUNT", email: email),
                               deviceCredential: "CREDENTIAL-FOR-HOST-1")
    }
}

private let accountServerAddress = "https://desktop.example:9443"

@MainActor private func makeAccount(_ storage: MemoryCredentialStorage) -> AccountSignIn {
    AccountSignIn(device: AccountDevice(role: .host, installationID: "host-1", name: "Mac mini"),
                  serverAddress: accountServerAddress, storage: storage, makeService: { _ in FakeAccountService() })
}

/// Registers, then stays open until closed, or throws `exit` when given one. It sends nothing after the registration,
/// like a Go service whose `shareCodeState` has not arrived yet.
@MainActor private final class AccountSocket: SignalingConnection {
    private let closed = AsyncStream.makeStream(of: Void.self)
    private(set) var sent: [SignalingMessage] = []
    /// What went out with the close, which `sent` does not see (DKS-499).
    private(set) var finalMessages: [SignalingMessage] = []
    private(set) var closeCodes: [NWProtocolWebSocket.CloseCode.Defined] = []
    private let exit: SignalingExit?

    init(exit: SignalingExit? = nil) { self.exit = exit }

    func send(_ message: SignalingMessage) async throws { sent.append(message) }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async {
        closeCodes.append(code)
        if let finalMessage { finalMessages.append(finalMessage) }
        closed.continuation.finish()
    }

    func abort() { closed.continuation.finish() }

    func run(registering register: @MainActor () async throws -> Void,
             receiving _: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        if let exit { throw exit }
        for await _ in closed.stream {}
        throw CancellationError()
    }
}

@MainActor private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
}

@MainActor private func makeEngine(_ signaling: HostSignaling) -> HostSessionEngine {
    HostSessionEngine(capture: Capture(), access: grantedHostPermissions(),
                      makePeer: { _, _ in OfferPeer() }, send: signaling.send)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signedInHostRegistersWithItsCredentialAfterARestart() async throws {
    let keychain = MemoryCredentialStorage()
    let firstLaunch = makeAccount(keychain)
    #expect(firstLaunch.state == .signedOut(reason: nil))
    await firstLaunch.signIn(email: "owner@example.com", password: "correct horse battery")
    #expect(keychain.credential?.credential == "CREDENTIAL-FOR-HOST-1")

    // A new launch finds the credential in the keychain and does not ask to sign in.
    let account = makeAccount(keychain)
    #expect(account.credential?.credential == "CREDENTIAL-FOR-HOST-1")
    let socket = AccountSocket()
    let signaling = HostSignaling(account: account)
    let engine = makeEngine(signaling)
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.connectionState == .connected }

    let registration = try #require(socket.sent.first)
    #expect(registration.payload == .registerHost(name: "Mac mini", installationID: "host-1"))
    #expect(registration.deviceCredential == "CREDENTIAL-FOR-HOST-1")
    await signaling.shutdown(engine: engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func rejectedCredentialSignsTheHostOutWithoutRetrying() async throws {
    let keychain = MemoryCredentialStorage()
    let account = makeAccount(keychain)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    var delays: [Duration] = []
    let signaling = HostSignaling(account: account,
                                  sleep: { delays.append($0) })
    var rejections = 0
    signaling.onSignInRequired = { rejections += 1 }
    let engine = makeEngine(signaling)
    var connections = 0
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        connections += 1
        return AccountSocket(exit: .credentialRejected)
    }

    try await waitUntil { signaling.connectionState == .signedOut }
    #expect(keychain.credential == nil)
    guard case .signedOut(reason: .some) = account.state else {
        Issue.record("the account should explain why it signed out: \(account.state)")
        return
    }
    #expect(rejections == 1)
    let row = engine.menuStatus(goService: signaling.connectionState).goService
    #expect(row.detail == "未登录 · 登录…")
    #expect(row.action == .openSignIn)
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections == 1)
    #expect(delays.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutForgetsTheCredentialAndDisconnects() async throws {
    let keychain = MemoryCredentialStorage()
    let account = makeAccount(keychain)
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let socket = AccountSocket()
    var delays: [Duration] = []
    let signaling = HostSignaling(account: account,
                                  sleep: { delays.append($0) })
    let engine = makeEngine(signaling)
    var connections = 0
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        connections += 1
        return socket
    }
    try await waitUntil { signaling.connectionState == .connected }

    await signaling.signOut(engine: engine)
    #expect(keychain.credential == nil)
    #expect(account.state == .signedOut(reason: nil))
    #expect(signaling.connectionState == .signedOut)
    #expect(socket.closeCodes == [.goingAway])
    try await Task.sleep(for: .milliseconds(200))
    #expect(connections == 1)
    #expect(delays.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCannotReadItsCredentialWaitsForASignInAndKeepsTheKeychain() async throws {
    // The keychain holds a valid credential but cannot be read at launch. The host does not register without it
    // (DKS-510), and nothing deletes the one in the keychain.
    let keychain = MemoryCredentialStorage()
    await makeAccount(keychain).signIn(email: "owner@example.com", password: "correct horse battery")
    keychain.failsToLoad = true
    let account = makeAccount(keychain)
    #expect(account.credential == nil)
    let signaling = HostSignaling(account: account, sleep: { _ in })
    var rejections = 0
    signaling.onSignInRequired = { rejections += 1 }
    let engine = makeEngine(signaling)
    var connections = 0
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        connections += 1
        return AccountSocket()
    }

    #expect(signaling.connectionState == .accountRequired)
    #expect(keychain.credential?.credential == "CREDENTIAL-FOR-HOST-1")
    #expect(rejections == 0)
    let row = engine.menuStatus(goService: signaling.connectionState).goService
    #expect(row.detail == "未登录 · 登录…")
    #expect(row.action == .openSignIn)
    await signaling.shutdown(engine: engine)
    #expect(connections == 0)
}

/// A host that is not signed in waits for its sign-in, which connects it with the new credential.
@Test(.timeLimit(.minutes(1))) @MainActor func signingInConnectsWithTheNewCredential() async throws {
    let account = makeAccount(MemoryCredentialStorage())
    let signaling = HostSignaling(account: account)
    let engine = makeEngine(signaling)
    #expect(signaling.signInNotice == nil)
    var sockets: [AccountSocket] = []
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        let socket = AccountSocket()
        sockets.append(socket)
        return socket
    }
    #expect(signaling.connectionState == .accountRequired)
    #expect(signaling.signInNotice == nil)

    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    try await waitUntil { sockets.count == 1 && signaling.connectionState == .connected }
    #expect(sockets[0].sent.first?.deviceCredential == "CREDENTIAL-FOR-HOST-1")
    #expect(signaling.signInNotice == nil)

    // Signing out does not reconnect.
    await signaling.signOut(engine: engine)
    try await Task.sleep(for: .milliseconds(200))
    #expect(sockets.count == 1)
    #expect(signaling.connectionState == .signedOut)
    #expect(signaling.signInNotice == .offline)
    await signaling.shutdown(engine: engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aRejectedCredentialLeavesTheHostOffline() async throws {
    let account = makeAccount(MemoryCredentialStorage())
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let signaling = HostSignaling(account: account, sleep: { _ in })
    let engine = makeEngine(signaling)
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        AccountSocket(exit: .credentialRejected)
    }
    try await waitUntil { signaling.connectionState == .signedOut }
    #expect(signaling.signInNotice == .offline)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingInWhileSigningOutKeepsTheNewConnection() async throws {
    let account = makeAccount(MemoryCredentialStorage())
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    let signaling = HostSignaling(account: account)
    let engine = makeEngine(signaling)
    var sockets: [AccountSocket] = []
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
        let socket = AccountSocket()
        sockets.append(socket)
        return socket
    }
    try await waitUntil { signaling.connectionState == .connected }
    let signingOut = Task { await signaling.signOut(engine: engine) }
    // Signs in again before the sign-out's teardown finishes.
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    await signingOut.value
    try await waitUntil { sockets.count == 2 && signaling.connectionState == .connected }
    await signaling.shutdown(engine: engine)
}

@MainActor private final class FakeScreenLock: HostScreenLock {
    var isLocked = false {
        didSet { onChange?() }
    }
    var onChange: (@MainActor () -> Void)?
}

/// Holds each first-frame check until the test lets it run.
@MainActor private final class FrameCheckSleeps {
    private var waiting: [CheckedContinuation<Void, any Error>] = []
    let started = AsyncStream.makeStream(of: Duration.self)

    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            waiting.append(continuation)
            started.continuation.yield(duration)
        }
    }

    func fire() {
        waiting.removeFirst().resume()
    }

    func cancelAll() {
        for continuation in waiting { continuation.resume(throwing: CancellationError()) }
        waiting = []
    }
}

@MainActor private struct CaptureFixture {
    let peer = OfferPeer()
    let capture = Capture()
    let access = grantedHostPermissions()
    let lock = FakeScreenLock()
    let power = RecordingHostPower()
    let sleeps = FrameCheckSleeps()
    let clock = ManualClock()
    let host: HostSessionEngine
    private let sentMessages = SentMessages()
    var sent: [SignalingMessage] { sentMessages.messages }

    @MainActor init(deliversFrames: Bool = true) {
        capture.deliversFrameOnStart = deliversFrames
        let peer = peer
        let sentMessages = sentMessages
        let clock = clock
        host = HostSessionEngine(
            makeCapture: { [capture] in capture }, permissionProbe: capture, power: power, access: access,
            screenLock: lock, sleepBeforeFrameCheck: sleeps.sleep, now: { clock.now },
            makePeer: { _, _ in peer }, send: { sentMessages.messages.append($0) }
        )
    }

    @MainActor func startSession(openInput: Bool = true) async throws {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        await peer.onPathChange?(.direct)
        if openInput { peer.onInput?(.opened) }
        try #require(capture.startCount == 1)
        try #require(capture.sink != nil)
    }

    @MainActor func finish() async {
        await host.close()
        sleeps.cancelAll()
    }
}

@MainActor private final class SentMessages {
    var messages: [SignalingMessage] = []
}

@MainActor private final class ManualClock {
    var now = ContinuousClock.now
}

@Test(.timeLimit(.minutes(1))) @MainActor func lockingTheMacMiniReportsTheReasonAndResumesCaptureAfterUnlocking() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)

    fixture.lock.isLocked = true
    try await waitFor { capture.sink == nil }
    #expect(capture.sink == nil)
    #expect(host.captureInterruption == .screenLocked)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .screenLocked)])
    #expect(host.state == .direct)
    #expect(host.menuIcon == .error)
    let row = host.menuStatus(goService: .connected).session
    #expect(row.detail.contains("Mac mini 已锁屏"))
    #expect(row.action != nil)

    fixture.lock.isLocked = false
    try await waitFor { capture.sink != nil }
    #expect(capture.startCount == 2)
    try capture.expectFrameDelivered(to: peer.video)
    #expect(host.captureInterruption == nil)
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    #expect(host.menuIcon == .active)
    #expect(fixture.sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func revokingScreenRecordingReportsTheReasonAndResumesOnceGrantedAgain(needsRestart: Bool) async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)

    fixture.access.screenRecordingGranted = false
    // The reason goes out at once; stopping the stream finishes in its own task.
    try await waitFor { host.captureInterruption != nil && capture.sink == nil }
    #expect(host.captureInterruption == .screenRecordingRevoked)
    #expect(capture.sink == nil)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .screenRecordingRevoked)])
    #expect(host.state == .direct)

    if needsRestart { capture.check = { throw DisplayCaptureError.screenRecordingDenied } }
    fixture.access.screenRecordingGranted = true
    if needsRestart {
        try await waitFor { host.captureInterruption == .screenRecordingNeedsRestart }
        #expect(host.captureInterruption == .screenRecordingNeedsRestart)
        #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: .screenRecordingNeedsRestart))
        #expect(capture.startCount == 1)
    } else {
        try await waitFor { capture.sink != nil && host.captureInterruption == nil }
        #expect(capture.startCount == 2)
        try capture.expectFrameDelivered(to: peer.video)
        #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    }
    #expect(fixture.sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await fixture.finish()
}

private struct StreamFailure: Error {}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func captureStoppedBySystemReportsTheReasonAndRestarts(userDeclined: Bool) async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    if userDeclined {
        try await expectDeclinedCaptureShowsOnePermissionState(fixture)
        return
    }
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    let stopped = try #require(capture.onCaptureStopped)

    capture.startError = StreamFailure()
    stopped(StreamFailure())
    #expect(host.captureInterruption == .captureFailed)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .captureFailed)])
    // The next permission check comes within 2 s, but the first retry waits 2 s on the host clock.
    try await Task.sleep(for: .milliseconds(2_200))
    #expect(capture.startCount == 1)

    fixture.clock.now += .seconds(2)
    try await waitFor { capture.startCount == 2 }
    #expect(capture.startCount == 2)
    #expect(host.captureInterruption == .captureFailed)

    capture.startError = nil
    fixture.clock.now += .seconds(2)
    try await Task.sleep(for: .milliseconds(2_200))
    #expect(capture.startCount == 2, "A second failure doubles the wait")
    fixture.clock.now += .seconds(2)
    try await waitFor { host.captureInterruption == nil }
    try capture.expectFrameDelivered(to: peer.video)
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    #expect(host.state == .direct)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func streamStoppedWhileLockedRestartsRightAfterUnlocking() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    let stopped = try #require(capture.onCaptureStopped)

    fixture.lock.isLocked = true
    try await waitFor { capture.sink == nil }
    stopped(StreamFailure())
    #expect(host.captureInterruption == .screenLocked)

    // The host clock does not move: a backoff from the stop while locked would hold the restart.
    fixture.lock.isLocked = false
    try await waitFor { capture.sink != nil }
    #expect(capture.startCount == 2)
    #expect(host.captureInterruption == nil)
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    await fixture.finish()
}

/// ScreenCaptureKit declining the stream is a screen recording result, so the session row and the
/// permissions row read the same state, as they do when a session starts with the same error.
@MainActor private func expectDeclinedCaptureShowsOnePermissionState(_ fixture: CaptureFixture) async throws {
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    let stopped = try #require(capture.onCaptureStopped)

    capture.startError = DisplayCaptureError.screenRecordingDenied
    stopped(DisplayCaptureError.screenRecordingDenied)
    #expect(host.captureInterruption == .screenRecordingNeedsRestart)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .screenRecordingNeedsRestart)])
    #expect(host.permissions.screenRecording == .needsRestart)
    #expect(host.permissions.requiresGuidance)
    #expect(host.screenRecordingActions == [.restart])
    var menu = host.menuStatus(goService: .connected)
    #expect(menu.session.detail.contains(HostCaptureInterruption.screenRecordingNeedsRestart.title))
    #expect(menu.permissions.detail.contains("屏幕录制需重启生效"))
    // Retrying cannot help until the grant changes; the stream and the permission probe start the same way.
    fixture.clock.now += .seconds(60)
    try await Task.sleep(for: .milliseconds(2_200))
    #expect(capture.startCount == 1)

    capture.startError = nil
    fixture.access.screenRecordingGranted = false
    try await waitFor { host.permissions.screenRecording == .missing }
    #expect(host.captureInterruption == .screenRecordingRevoked)
    menu = host.menuStatus(goService: .connected)
    #expect(menu.session.detail.contains(HostCaptureInterruption.screenRecordingRevoked.title))
    #expect(menu.permissions.detail.contains("屏幕录制未授权"))

    fixture.access.screenRecordingGranted = true
    try await waitFor { host.captureInterruption == nil && capture.sink != nil }
    #expect(host.permissions.screenRecording == .available)
    #expect(!host.menuStatus(goService: .connected).permissions.detail.contains("屏幕录制"))
    #expect(capture.startCount == 2)
    try capture.expectFrameDelivered(to: peer.video)
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    #expect(host.state == .direct)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func disconnectedSharedDisplayKeepsTheSessionUntilItReturns() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    let reportChange = try #require(capture.onDisplayConfigurationChange)

    capture.mainDisplay = nil
    reportChange()
    try await waitFor { capture.sink == nil }
    #expect(host.captureInterruption == .displayDisconnected)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .displayDisconnected)])
    #expect(host.state == .direct)
    #expect(!peer.closed)

    capture.mainDisplay = Capture.initialDisplay
    reportChange()
    try await waitFor { capture.sink != nil }
    #expect(capture.startedDisplayIDs == [1, 1])
    #expect(host.captureInterruption == nil)
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    #expect(fixture.sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await fixture.finish()
}

/// DKS-272 replaces DKS-271's interim rule that a display coming back with another configuration ends the session.
@Test(.timeLimit(.minutes(1))) @MainActor func displayReturningWithAnotherConfigurationResumesTheSessionAtIt() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    let reportChange = try #require(capture.onDisplayConfigurationChange)

    capture.mainDisplay = nil
    reportChange()
    #expect(host.captureInterruption == .displayDisconnected)
    try await waitFor { capture.sink == nil }
    let returned = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 1600, height: 900), pixelSize: CGSize(width: 1600, height: 900)
    )
    capture.mainDisplay = returned
    reportChange()
    try await waitFor { capture.sink != nil && peer.captureStatuses.last == HostCaptureStatus(interruption: nil) }

    #expect(host.state == .direct)
    #expect(capture.startedDisplayIDs == [1, 1])
    #expect(capture.outputSize == returned.pixelSize)
    #expect(host.captureInterruption == nil)
    #expect(peer.captureStatuses.contains { $0.displayChange == .resolution })
    #expect(fixture.sent == [SignalingMessage(.offer(sessionID: "s", sdp: "local-offer"))])
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func missingFirstFrameWakesTheDisplayAndRestartsCaptureOnce() async throws {
    let fixture = CaptureFixture(deliversFrames: false)
    var checks = fixture.sleeps.started.stream.makeAsyncIterator()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    #expect(await checks.next() == .seconds(2))
    let activityBeforeCheck = fixture.power.events.filter { $0 == .declareUserActivity }.count

    fixture.sleeps.fire()
    try await waitFor { capture.startCount == 2 }
    #expect(capture.startCount == 2)
    #expect(fixture.power.events.filter { $0 == .declareUserActivity }.count == activityBeforeCheck + 1)
    #expect(host.captureInterruption == nil)
    #expect(await checks.next() == .seconds(2))

    fixture.sleeps.fire()
    try await waitFor { host.captureInterruption != nil }
    #expect(host.captureInterruption == .noFrames)
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: .noFrames)])
    #expect(capture.startCount == 2)

    capture.frameCounts.delivered += 1
    try await waitFor { host.captureInterruption == nil }
    #expect(peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func firstFrameInTimeNeedsNoRestart() async throws {
    let fixture = CaptureFixture()
    var checks = fixture.sleeps.started.stream.makeAsyncIterator()
    try await fixture.startSession()
    _ = await checks.next()
    fixture.sleeps.fire()
    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.capture.startCount == 1)
    #expect(fixture.host.captureInterruption == nil)
    #expect(fixture.peer.captureStatuses.isEmpty)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureInterruptionIsSentWhenTheInputChannelOpens() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession(openInput: false)
    fixture.lock.isLocked = true
    #expect(fixture.host.captureInterruption == .screenLocked)
    #expect(fixture.peer.captureStatuses.isEmpty)

    fixture.peer.onInput?(.opened)
    #expect(fixture.peer.captureStatuses == [HostCaptureStatus(interruption: .screenLocked)])
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureStatusWaitsForInputChannelCapacity() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    fixture.peer.hasInputBufferCapacity = false
    fixture.lock.isLocked = true
    #expect(fixture.peer.captureStatuses.isEmpty)

    fixture.peer.hasInputBufferCapacity = true
    try await waitFor { !fixture.peer.captureStatuses.isEmpty }
    #expect(fixture.peer.captureStatuses == [HostCaptureStatus(interruption: .screenLocked)])
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func endingTheSessionClearsTheCaptureInterruption() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    fixture.lock.isLocked = true
    try #require(fixture.host.captureInterruption == .screenLocked)

    await fixture.host.disconnect()
    #expect(fixture.host.captureInterruption == nil)
    #expect(fixture.host.menuIcon == .idle)
    fixture.lock.isLocked = false
    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.capture.startCount == 1)
    await fixture.finish()
}

enum PausedCapture: String, CaseIterable, Sendable {
    case screenLocked, streamFailedAwaitingRetry
}

/// DKS-470 with DKS-271: the controller's session-end notice over the input channel goes through the same
/// teardown as any other end, so a paused capture and its pending retry stop with the session.
@Test(.timeLimit(.minutes(1)), arguments: PausedCapture.allCases)
@MainActor func sessionEndOverInputDuringPausedCaptureEndsTheSessionWithoutARetry(paused: PausedCapture) async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let (host, capture, peer) = (fixture.host, fixture.capture, fixture.peer)
    switch paused {
    case .screenLocked:
        fixture.lock.isLocked = true
        try await waitFor { capture.sink == nil }
        try #require(host.captureInterruption == .screenLocked)
    case .streamFailedAwaitingRetry:
        let stopped = try #require(capture.onCaptureStopped)
        stopped(StreamFailure())
        try #require(host.captureInterruption == .captureFailed)
    }

    peer.onInput?(.sessionEnded(nil))
    #expect(host.state == .disconnected(.peerEnded))
    #expect(host.captureInterruption == nil)
    #expect(host.menuIcon == .idle)
    try await waitFor { fixture.sent.contains(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded))) }

    // Nothing that blocked capture is left, and the retry backoff has long passed: nothing restarts capture.
    fixture.lock.isLocked = false
    fixture.clock.now += .seconds(60)
    try await Task.sleep(for: .milliseconds(2_200))
    #expect(capture.startCount == 1)
    #expect(capture.sink == nil)
    #expect(capture.onCaptureStopped == nil)
    #expect(host.state == .disconnected(.peerEnded))
    #expect(peer.captureStatuses == [HostCaptureStatus(interruption: paused == .screenLocked ? .screenLocked : .captureFailed)])
    #expect(fixture.sent.filter { $0.kind == .sessionEnded }.count == 1)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func lockAndUnlockDuringACaptureRestartLeavesCaptureRunning() async throws {
    let fixture = CaptureFixture(deliversFrames: false)
    let starting = SuspendedAdapterCalls()
    defer { starting.finishPending() }
    var checks = fixture.sleeps.started.stream.makeAsyncIterator()
    try await fixture.startSession()
    let capture = fixture.capture
    _ = await checks.next()

    capture.begin = starting.start
    var starts = starting.started.stream.makeAsyncIterator()
    fixture.sleeps.fire()
    let restart = try #require(await starts.next())
    capture.begin = {}
    fixture.lock.isLocked = true
    #expect(fixture.host.captureInterruption == .screenLocked)
    fixture.lock.isLocked = false
    starting.finish(restart)

    try await waitFor { capture.startCount == 3 && capture.sink != nil }
    #expect(capture.startCount == 3)
    #expect(capture.sink != nil)
    #expect(fixture.host.captureInterruption == nil)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func displayReturningWithAnotherConfigurationResumesWithoutANotification() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    let capture = fixture.capture
    let reportChange = try #require(capture.onDisplayConfigurationChange)

    capture.mainDisplay = nil
    reportChange()
    #expect(fixture.host.captureInterruption == .displayDisconnected)
    // AppKit can report the change before the display is back online; the periodic check finds it.
    capture.mainDisplay = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 1600, height: 900), pixelSize: CGSize(width: 1600, height: 900)
    )
    try await waitFor { capture.startCount == 2 && capture.sink != nil }
    #expect(fixture.host.state == .direct)
    #expect(capture.outputSize == CGSize(width: 1600, height: 900))
    #expect(fixture.host.captureInterruption == nil)
    await fixture.finish()
}

@Test(.timeLimit(.minutes(1))) @MainActor func closedInputChannelKeepsItsRecoveryHintDuringACaptureInterruption() async throws {
    let fixture = CaptureFixture()
    try await fixture.startSession()
    fixture.lock.isLocked = true
    fixture.peer.onInput?(.closed)

    let row = fixture.host.menuStatus(goService: .connected).session
    #expect(row.detail.contains("暂时不能操作这台 Mac"))
    #expect(fixture.host.menuIcon == .error)
    await fixture.finish()
}

// MARK: - Host state on the controller's host card and the connected time in the menu (DKS-276)

private func hostStates(in sent: [SignalingMessage]) -> [[HostStatus]] {
    sent.compactMap { message in
        if case let .hostState(status) = message.payload { status } else { nil }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostReportsLocalUseAndTheLockedScreenToTheGoService() async throws {
    var idle: TimeInterval = 600
    let lock = FakeScreenLock()
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), screenLock: lock,
        secondsSinceLocalInput: { idle }, makePeer: { _, _ in OfferPeer() }, send: connection.send
    )
    let signaling = Task { try? await host.runSignaling(on: connection, name: "Mac mini", installationID: "host") }
    try await waitFor { !connection.sent.isEmpty }
    // Nothing to report yet: an idle, unlocked host sends no state.
    #expect(hostStates(in: connection.sent) == [])

    lock.isLocked = true
    try await waitFor { hostStates(in: connection.sent).last == [.screenLocked] }
    lock.isLocked = false
    try await waitFor { hostStates(in: connection.sent).last == [] }

    // The two-second check reads the idle time; two minutes without input clears it again.
    idle = 3
    try await waitFor { hostStates(in: connection.sent).last == [.localUserActive] }
    idle = 121
    try await waitFor { hostStates(in: connection.sent).last == [] }
    #expect(hostStates(in: connection.sent) == [[.screenLocked], [], [.localUserActive], []])

    connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostReportsMissingPermissionsAndItsSession() async throws {
    let access = PermissionAccess(screenRecording: false, accessibility: false)
    let capture = Capture()
    capture.check = { throw DisplayCaptureError.screenRecordingDenied }
    let connection = HostSignalingConnection()
    let host = HostSessionEngine(
        capture: capture, access: access, secondsSinceLocalInput: { 600 },
        makePeer: { _, _ in OfferPeer() }, send: connection.send
    )
    let signaling = Task { try? await host.runSignaling(on: connection, name: "Mac mini", installationID: "host") }
    try await waitFor { hostStates(in: connection.sent).last == [.screenRecordingMissing, .accessibilityMissing] }

    access.screenRecordingGranted = true
    access.accessibilityGranted = true
    capture.check = {}
    try await waitFor { hostStates(in: connection.sent).last == [] }

    connection.incoming.continuation.yield(goSessionStart("s"))
    try await waitFor { hostStates(in: connection.sent).last == [.inSession] }
    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    try await waitFor { hostStates(in: connection.sent).last == [] }

    connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostStateQueuedForAClosedConnectionDoesNotReachTheNextOne() async throws {
    let lock = FakeScreenLock()
    let first = HostSignalingConnection()
    let release = AsyncStream.makeStream(of: Void.self)
    first.beforeReturningFromSend = { message in
        guard case .hostState = message.payload else { return }
        for await _ in release.stream { break }
    }
    var current = first
    let host = HostSessionEngine(
        capture: Capture(), access: grantedHostPermissions(), screenLock: lock, secondsSinceLocalInput: { 600 },
        makePeer: { _, _ in OfferPeer() }, send: { try await current.send($0) }
    )
    let firstRun = Task { try? await host.runSignaling(on: first, name: "Mac mini", installationID: "host") }
    try await waitFor { !first.sent.isEmpty }
    // The first report hangs on a dying connection and the next one waits behind it.
    lock.isLocked = true
    try await waitFor { hostStates(in: first.sent) == [[.screenLocked]] }
    lock.isLocked = false
    first.abort()
    await firstRun.value

    let second = HostSignalingConnection()
    current = second
    let secondRun = Task { try? await host.runSignaling(on: second, name: "Mac mini", installationID: "host") }
    try await waitFor { !second.sent.isEmpty }
    release.continuation.finish()
    try await Task.sleep(for: .milliseconds(200))
    #expect(hostStates(in: second.sent) == [])
    lock.isLocked = true
    try await waitFor { hostStates(in: second.sent) == [[.screenLocked]] }
    #expect(second.sent.first?.kind == .registerHost)

    second.abort()
    await secondRun.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteInputDuringASessionIsNotLocalUse() async throws {
    var clock = ContinuousClock.now
    var lastInput = clock - .seconds(600)
    let peer = OfferPeer()
    let connection = HostSignalingConnection()
    let capture = Capture()
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(),
        secondsSinceLocalInput: { (clock - lastInput) / .seconds(1) },
        inject: { _ in
            // macOS counts posted events as input too.
            lastInput = clock
            return true
        },
        now: { clock }, makePeer: { _, _ in peer }, send: connection.send
    )
    let signaling = Task { try? await host.runSignaling(on: connection, name: "Mac mini", installationID: "host") }
    try await waitFor { !connection.sent.isEmpty }
    connection.incoming.continuation.yield(goSessionStart("s"))
    try await waitFor { hostStates(in: connection.sent).last == [.inSession] }
    await peer.onPathChange?(.direct)
    let sendInput = try #require(peer.onInput)
    sendInput(.opened)
    clock += .seconds(30)
    sendInput(.message(InputMessage(1, .move(CGPoint(x: 10, y: 10)))))
    try await waitFor { lastInput == clock }

    connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    try await waitFor { hostStates(in: connection.sent).last == [] }
    // The next checks still see the controller's last input as the latest one: nobody is at the Mac mini.
    try await Task.sleep(for: .milliseconds(2_200))
    #expect(hostStates(in: connection.sent) == [[.inSession], []])

    // Someone moves the mouse on the Mac mini after the session.
    clock += .seconds(5)
    lastInput = clock
    try await waitFor { hostStates(in: connection.sent).last == [.localUserActive] }

    connection.abort()
    await signaling.value
}

@MainActor private func openSession(
    _ host: HostSessionEngine, _ peer: OfferPeer, id: String, reconnecting: Bool = false
) async throws {
    try await host.receive(SignalingMessage(.sessionStarted(
        sessionID: id, iceServers: [], controllerName: "工作电脑", controllerInstallationID: "controller-1",
        reconnecting: reconnecting
    )))
    await peer.onPathChange?(.direct)
    peer.onInput?(.opened)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostMenuShowsConnectedTimeInMinutesAcrossAnAutomaticReconnect() async throws {
    var clock = ContinuousClock.now
    var peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(), now: { clock },
        makePeer: { _, _ in peer }, send: { _ in }
    )
    func sessionRow() -> String { host.menuStatus(goService: .connected, now: clock).session.detail }

    try await openSession(host, peer, id: "first")
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 不到 1 分钟")
    clock += .seconds(12 * 60 + 59)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 12 分钟")
    clock += .seconds(60 * 60 - 12 * 60 - 59)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 1 小时")
    clock += .seconds(12 * 60)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 1 小时 12 分")

    // The network fails and the controller reconnects on its own: the time goes on from where it was.
    await peer.onPathChange?(.failed)
    clock += .seconds(20)
    peer = OfferPeer()
    try await openSession(host, peer, id: "replacement", reconnecting: true)
    clock += .seconds(60)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 1 小时 13 分")

    // Starting again by hand is a new session.
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "replacement", reason: .peerEnded)))
    peer = OfferPeer()
    try await openSession(host, peer, id: "manual", reconnecting: true)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 不到 1 分钟")
    clock += .seconds(72 * 60)
    #expect(sessionRow() == "工作电脑 · 直连 · 已连接 1 小时 12 分")
    await host.disconnect()
}

// MARK: - Share codes (DKS-488)

/// A Go service that offers share codes: after the registration it says which code is current, and it answers a
/// `createShareCode` with the next code from `codes`.
@MainActor private final class ShareCodeSocket: SignalingConnection {
    private let incoming = AsyncStream.makeStream(of: SignalingMessage.self)
    private(set) var sent: [SignalingMessage] = []
    private(set) var finalMessages: [SignalingMessage] = []
    private let currentCodeID: String?
    private var codes: [HostShareCode]
    var failsNextCreation = false

    init(currentCodeID: String?, codes: [HostShareCode] = []) {
        self.currentCodeID = currentCodeID
        self.codes = codes
    }

    func send(_ message: SignalingMessage) async throws {
        sent.append(message)
        guard message.kind == .createShareCode else { return }
        if failsNextCreation || codes.isEmpty {
            failsNextCreation = false
            incoming.continuation.yield(SignalingMessage(.shareCodeState(codeID: currentCodeID, failed: true)))
        } else {
            let next = codes.removeFirst()
            incoming.continuation.yield(SignalingMessage(.shareCode(code: next.code, codeID: next.codeID)))
        }
    }

    func close(with _: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async {
        if let finalMessage { finalMessages.append(finalMessage) }
        incoming.continuation.finish()
    }

    func abort() { incoming.continuation.finish() }

    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        try await receive(SignalingMessage(.shareCodeState(codeID: currentCodeID)))
        for await message in incoming.stream { try await receive(message) }
        throw CancellationError()
    }
}

@MainActor private func signedInHost() async -> AccountSignIn {
    let account = makeAccount(MemoryCredentialStorage())
    await account.signIn(email: "owner@example.com", password: "correct horse battery")
    return account
}

@Test(.timeLimit(.minutes(1))) @MainActor func aHostCreatesAShareCodeAndShowsItAgainAfterARestart() async throws {
    let keychain = MemoryShareCodeStore<HostShareCode>()
    let account = await signedInHost()
    let socket = ShareCodeSocket(currentCodeID: nil, codes: [HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1")])
    let signaling = HostSignaling(account: account, shareCodes: keychain)
    let engine = makeEngine(signaling)
    #expect(signaling.shareCode == HostShareCodeStatus())
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.shareCode.available }
    #expect(signaling.shareCode.code == nil)

    signaling.createShareCode()
    try await waitUntil { signaling.shareCode.code != nil }
    #expect(signaling.shareCode == HostShareCodeStatus(available: true, code: "7K3M-Q9TD-2XWB"))
    #expect(socket.sent.filter { $0.kind == .createShareCode }.count == 1)
    #expect(keychain.load() == HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1"))
    await signaling.shutdown(engine: engine)

    // The next launch shows the kept code, and keeps it while the Go service says it is still current.
    let restarted = HostSignaling(account: account, shareCodes: keychain)
    #expect(restarted.shareCode.code == "7K3M-Q9TD-2XWB")
    let restartedEngine = makeEngine(restarted)
    restarted.connect(engine: restartedEngine, name: "Mac mini", installationID: "host-1") {
        ShareCodeSocket(currentCodeID: "code-1")
    }
    try await waitUntil { restarted.shareCode.available }
    #expect(restarted.shareCode.code == "7K3M-Q9TD-2XWB")
    await restarted.shutdown(engine: restartedEngine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aHostForgetsAShareCodeTheGoServiceNoLongerHas() async throws {
    let keychain = MemoryShareCodeStore(HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1"))
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: keychain)
    let engine = makeEngine(signaling)
    // For example the host signed in again, so the code of its old credential stopped working.
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { ShareCodeSocket(currentCodeID: nil) }
    try await waitUntil { signaling.shareCode.available }
    #expect(signaling.shareCode.code == nil)
    #expect(keychain.load() == nil)
    await signaling.shutdown(engine: engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aShareCodeThatCouldNotBeCreatedSaysSoAndKeepsTheOldOne() async throws {
    let keychain = MemoryShareCodeStore(HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1"))
    let socket = ShareCodeSocket(currentCodeID: "code-1")
    socket.failsNextCreation = true
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: keychain)
    let engine = makeEngine(signaling)
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.shareCode.available }
    signaling.createShareCode()
    try await waitUntil { signaling.shareCode.failed }
    #expect(signaling.shareCode == HostShareCodeStatus(available: true, code: "7K3M-Q9TD-2XWB", failed: true))
    await signaling.shutdown(engine: engine)
}

/// Registered, but the `shareCodeState` that follows the registration has not arrived: no code can be made yet.
@Test(.timeLimit(.minutes(1))) @MainActor func noShareCodeIsMadeBeforeTheGoServiceSaysWhichIsCurrent() async throws {
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: MemoryShareCodeStore())
    let engine = makeEngine(signaling)
    let socket = AccountSocket()
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.connectionState == .connected }
    signaling.createShareCode()
    try await Task.sleep(for: .milliseconds(100))
    #expect(!signaling.shareCode.available)
    #expect(!socket.sent.contains { $0.kind == .createShareCode })
    await signaling.shutdown(engine: engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutForgetsTheShareCode() async throws {
    let keychain = MemoryShareCodeStore(HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1"))
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: keychain)
    let engine = makeEngine(signaling)
    let socket = ShareCodeSocket(currentCodeID: "code-1")
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.shareCode.available }
    await signaling.signOut(engine: engine)
    #expect(signaling.shareCode == HostShareCodeStatus())
    #expect(keychain.load() == nil)
    // The Go service deletes the code too, with the message sent before the close.
    #expect(socket.finalMessages == [SignalingMessage(.deleteShareCode)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutWithoutAShareCodeBeforeTheGoServiceAnswersSendsNoRetirement() async throws {
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: MemoryShareCodeStore())
    let engine = makeEngine(signaling)
    let socket = AccountSocket()
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.connectionState == .connected }
    await signaling.signOut(engine: engine)
    #expect(socket.closeCodes == [.goingAway])
    // `deleteShareCode` would go out with the close, not through `send` (DKS-499).
    #expect(socket.finalMessages.isEmpty)
    #expect(!socket.sent.contains { $0.kind == .deleteShareCode })
}

@Test(.timeLimit(.minutes(1))) @MainActor func signingOutBeforeTheGoServiceSaysWhichShareCodeIsCurrentStillDeletesIt() async throws {
    let keychain = MemoryShareCodeStore(HostShareCode(code: "7K3M-Q9TD-2XWB", codeID: "code-1"))
    let signaling = HostSignaling(account: await signedInHost(), shareCodes: keychain)
    let engine = makeEngine(signaling)
    // Registered, but the `shareCodeState` that follows the registration has not arrived (DKS-499).
    let socket = AccountSocket()
    signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") { socket }
    try await waitUntil { signaling.connectionState == .connected }
    #expect(!signaling.shareCode.available)
    await signaling.signOut(engine: engine)
    #expect(socket.finalMessages == [SignalingMessage(.deleteShareCode)])
    #expect(keychain.load() == nil)
}

// MARK: - Screen thumbnails for the controllers' host cards (DKS-515)

/// Holds the thumbnail reporter's sleeps until the test fires them; a cancelled one ends at once.
@MainActor private final class ThumbnailSleeps {
    private var waiting: [(id: Int, duration: Duration, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextID = 0
    var durations: [Duration] { waiting.map(\.duration) }

    func sleep(_ duration: Duration) async throws {
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, duration, continuation))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    func fire() {
        waiting.removeFirst().continuation.resume()
    }

    private func cancel(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// A fake screenshot: never the real screen. `picture` stands for what the display shows.
@MainActor private final class ThumbnailCamera {
    var picture: UInt8 = 1
    private(set) var captures = 0

    func capture() async throws -> HostThumbnailImage {
        captures += 1
        return HostThumbnailImage(jpeg: Data([0xFF, 0xD8, 0xFF, picture]), width: 320, height: 200)
    }
}

private let thumbnailWallClock = Date(timeIntervalSince1970: 1_800_000_000)

@MainActor private struct ThumbnailFixture {
    let camera = ThumbnailCamera()
    let sleeps = ThumbnailSleeps()
    let clock = ManualClock()
    let lock = FakeScreenLock()
    let connection = HostSignalingConnection()
    let peer = OfferPeer()
    let capture = Capture()
    let defaults: UserDefaults
    let host: HostSessionEngine

    init(defaults: UserDefaults? = nil) {
        let defaults = defaults ?? MemoryDefaults()
        self.defaults = defaults
        let (clock, peer, capture) = (clock, peer, capture)
        host = HostSessionEngine(
            makeCapture: { capture }, permissionProbe: capture, access: grantedHostPermissions(), screenLock: lock,
            secondsSinceLocalInput: { 600 },
            thumbnails: HostThumbnailing(capture: camera.capture, sleep: sleeps.sleep,
                                         wallClock: { thumbnailWallClock }, defaults: defaults),
            now: { clock.now }, makePeer: { _, _ in peer }, send: connection.send
        )
    }

    var sentReports: [HostThumbnailReport] {
        connection.sent.compactMap { message in
            if case let .hostThumbnail(report) = message.payload { report } else { nil }
        }
    }

    var sentThumbnails: [HostThumbnailUpdate] { sentReports.compactMap(\.update) }

    func picture(_ picture: UInt8) -> HostThumbnailUpdate {
        .image(HostThumbnail(jpeg: Data([0xFF, 0xD8, 0xFF, picture]), capturedAt: thumbnailWallClock, width: 320, height: 200))
    }

    func run() -> Task<Void, Never> {
        Task { [host, connection] in try? await host.runSignaling(on: connection, name: "Mac mini", installationID: "host") }
    }

    /// Lets the next minute pass.
    func nextMinute() async throws {
        try await waitFor { sleeps.durations == [.seconds(60)] }
        try #require(sleeps.durations == [.seconds(60)])
        clock.now += .seconds(60)
        sleeps.fire()
    }

    func startSession() async throws {
        connection.incoming.continuation.yield(goSessionStart("s"))
        try await waitFor { host.state.active }
        try #require(host.state.active)
    }

    func endSession() async throws {
        connection.incoming.continuation.yield(SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
        try await waitFor { !host.state.active }
        try #require(!host.state.active)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsAThumbnailEveryMinuteWithoutASessionUnlessTheScreenIsTheSame() async throws {
    let fixture = ThumbnailFixture()
    let signaling = fixture.run()
    // The first one goes out once the host registers and its screen recording check passes.
    try await waitFor { fixture.sentThumbnails.count == 1 }
    #expect(fixture.sentThumbnails == [fixture.picture(1)])
    #expect(fixture.connection.sent.first?.kind == .registerHost)

    fixture.camera.picture = 2
    try await fixture.nextMinute()
    try await waitFor { fixture.sentThumbnails.count == 2 }
    #expect(fixture.sentThumbnails == [fixture.picture(1), fixture.picture(2)])

    // The same picture again is not sent.
    try await fixture.nextMinute()
    try await waitFor { fixture.camera.captures == 3 }
    try await waitFor { fixture.sleeps.durations == [.seconds(60)] }
    #expect(fixture.sentThumbnails == [fixture.picture(1), fixture.picture(2)])

    fixture.connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostTakesNoThumbnailDuringASessionAndOneRightAfterIt() async throws {
    let fixture = ThumbnailFixture()
    let signaling = fixture.run()
    try await waitFor { fixture.sentThumbnails.count == 1 }

    try await fixture.startSession()
    fixture.camera.picture = 2
    try await fixture.nextMinute()
    try await fixture.nextMinute()
    #expect(fixture.camera.captures == 1)

    // Right after the session ends, the cards get the screen as it is now, not at the next two-second check.
    fixture.clock.now += .seconds(1)
    try await fixture.endSession()
    try await waitFor(timeout: .seconds(1)) { fixture.sentThumbnails.count == 2 }
    #expect(fixture.sentThumbnails == [fixture.picture(1), fixture.picture(2)])
    #expect(fixture.camera.captures == 2)

    // A session within 20 seconds of the last thumbnail: the next one waits until 22 seconds have passed, as the Go
    // service would drop it within 20 of the last one it got.
    try await fixture.startSession()
    fixture.clock.now += .seconds(5)
    fixture.camera.picture = 3
    try await fixture.endSession()
    try await waitFor { fixture.sleeps.durations == [.seconds(17)] }
    #expect(fixture.sleeps.durations == [.seconds(17)])
    #expect(fixture.camera.captures == 2)
    fixture.clock.now += .seconds(17)
    fixture.sleeps.fire()
    try await waitFor { fixture.sentThumbnails.count == 3 }
    #expect(fixture.sentThumbnails.last == fixture.picture(3))

    fixture.connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostTakesNoThumbnailWhileTheScreenIsLockedAndReportsTheLock() async throws {
    let fixture = ThumbnailFixture()
    let signaling = fixture.run()
    try await waitFor { fixture.sentThumbnails.count == 1 }

    fixture.lock.isLocked = true
    try await waitFor { hostStates(in: fixture.connection.sent).last == [.screenLocked] }
    #expect(hostStates(in: fixture.connection.sent).last == [.screenLocked])
    fixture.camera.picture = 2
    try await fixture.nextMinute()
    try await fixture.nextMinute()
    #expect(fixture.camera.captures == 1)
    #expect(fixture.sentThumbnails == [fixture.picture(1)])

    // Once unlocked, the owed thumbnail goes out at once.
    fixture.lock.isLocked = false
    try await waitFor { fixture.sentThumbnails.count == 2 }
    #expect(fixture.sentThumbnails == [fixture.picture(1), fixture.picture(2)])

    fixture.connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func turningThumbnailsOffClearsTheCardAndStopsUploading() async throws {
    let fixture = ThumbnailFixture()
    let signaling = fixture.run()
    try await waitFor { fixture.sentThumbnails.count == 1 }
    #expect(fixture.host.showsThumbnails)

    fixture.host.setShowsThumbnails(false)
    #expect(!fixture.host.showsThumbnails)
    try await waitFor { fixture.sentThumbnails.count == 2 }
    #expect(fixture.sentThumbnails == [fixture.picture(1), .cleared])
    try await waitFor { fixture.sleeps.durations.isEmpty }
    #expect(fixture.sleeps.durations.isEmpty)

    // Nothing more: not after a session either.
    try await fixture.startSession()
    try await fixture.endSession()
    try await Task.sleep(for: .milliseconds(200))
    #expect(fixture.camera.captures == 1)
    #expect(fixture.sentThumbnails == [fixture.picture(1), .cleared])
    fixture.connection.abort()
    await signaling.value

    // The setting stays off for the next start of the host.
    let restarted = ThumbnailFixture(defaults: fixture.defaults)
    #expect(!restarted.host.showsThumbnails)
    let next = restarted.run()
    try await waitFor { !restarted.connection.sent.isEmpty }
    try await Task.sleep(for: .milliseconds(200))
    #expect(restarted.camera.captures == 0)
    #expect(restarted.sentThumbnails.isEmpty)

    // Turned on again, it sends one right away.
    restarted.host.setShowsThumbnails(true)
    try await waitFor { restarted.sentThumbnails.count == 1 }
    #expect(restarted.sentThumbnails == [restarted.picture(1)])
    restarted.connection.abort()
    await next.value
}

@Test func thumbnailsAreAbout320PixelsWideAndFitIn30KB() throws {
    #expect(HostThumbnailEncoder.size(for: CGSize(width: 2560, height: 1600)) == (320, 200))
    #expect(HostThumbnailEncoder.size(for: CGSize(width: 1920, height: 1080)) == (320, 180))
    #expect(HostThumbnailEncoder.size(for: CGSize(width: 1080, height: 1920)) == (320, 569))

    // A busy picture: neighbouring pixels differ.
    let (width, height) = (320, 200)
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for index in stride(from: 0, to: pixels.count, by: 4) {
        let pixel = index / 4
        pixels[index] = UInt8(truncatingIfNeeded: (pixel &* 2_654_435_761) >> 13)
        pixels[index + 1] = UInt8(truncatingIfNeeded: pixel % width * 255 / width)
        pixels[index + 2] = UInt8(truncatingIfNeeded: pixel / width * 255 / height)
    }
    let image = try pixels.withUnsafeMutableBytes { buffer in
        let context = try #require(CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        return try #require(context.makeImage())
    }
    let jpeg = try #require(HostThumbnailEncoder.jpeg(image))
    #expect(jpeg.count <= 30 * 1024)
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == 320)
    #expect(decoded.height == 200)
}

@Test(.timeLimit(.minutes(1))) @MainActor func shareCodeUsersSeeTheThumbnailOnlyOnceTheHostLetsThem() async throws {
    let fixture = ThumbnailFixture()
    #expect(!fixture.host.showsThumbnailsToShareCodeUsers)
    let signaling = fixture.run()
    // Off by default: every thumbnail tells the Go service to keep it from share code users.
    try await waitFor { fixture.sentThumbnails.count == 1 }
    #expect(fixture.sentReports == [HostThumbnailReport(fixture.picture(1), showToShareCodeUsers: false)])

    // Turning it on says so at once, without waiting for the next picture; the next one carries it too.
    fixture.host.setShowsThumbnailsToShareCodeUsers(true)
    #expect(fixture.host.showsThumbnailsToShareCodeUsers)
    try await waitFor { fixture.sentReports.count == 2 }
    #expect(fixture.sentReports.last == HostThumbnailReport(nil, showToShareCodeUsers: true))
    fixture.camera.picture = 2
    try await fixture.nextMinute()
    try await waitFor { fixture.sentReports.count == 3 }
    #expect(fixture.sentReports.last == HostThumbnailReport(fixture.picture(2), showToShareCodeUsers: true))

    // Off again, at once; turning thumbnails off altogether keeps it off for share code users too.
    fixture.host.setShowsThumbnailsToShareCodeUsers(false)
    try await waitFor { fixture.sentReports.count == 4 }
    #expect(fixture.sentReports.last == HostThumbnailReport(nil, showToShareCodeUsers: false))
    fixture.host.setShowsThumbnails(false)
    try await waitFor { fixture.sentReports.count == 5 }
    #expect(fixture.sentReports.last == HostThumbnailReport(.cleared, showToShareCodeUsers: false))
    fixture.connection.abort()
    await signaling.value

    // The setting stays for the next start of the host.
    fixture.defaults.set(true, forKey: "showsScreenThumbnailsToShareCodeUsers")
    #expect(ThumbnailFixture(defaults: fixture.defaults).host.showsThumbnailsToShareCodeUsers)
}

@Test(.timeLimit(.minutes(1))) @MainActor func aThumbnailTakenAsTheScreenUnlocksFollowsTheUnlockedState() async throws {
    let fixture = ThumbnailFixture()
    let release = AsyncStream.makeStream(of: Void.self)
    var holdsStateReports = false
    fixture.connection.beforeReturningFromSend = { message in
        guard holdsStateReports, case .hostState = message.payload else { return }
        for await _ in release.stream { break }
    }
    fixture.lock.isLocked = true
    let signaling = fixture.run()
    try await waitFor { hostStates(in: fixture.connection.sent) == [[.screenLocked]] }

    // The report that the screen is unlocked is slow to go out; the thumbnail taken right away waits for it.
    holdsStateReports = true
    fixture.lock.isLocked = false
    try await waitFor { hostStates(in: fixture.connection.sent).count == 2 }
    try await waitFor { fixture.camera.captures == 1 }
    try await Task.sleep(for: .milliseconds(100))
    #expect(fixture.sentThumbnails.isEmpty)
    release.continuation.finish()
    try await waitFor { fixture.sentThumbnails.count == 1 }
    let kinds = fixture.connection.sent.map(\.kind).filter { $0 == .hostState || $0 == .hostThumbnail }
    #expect(kinds == [.hostState, .hostState, .hostThumbnail])

    fixture.connection.abort()
    await signaling.value
}

@Test(.timeLimit(.minutes(1))) @MainActor func unlockingWithinAMinuteSendsTheSameScreenAgainAtOnce() async throws {
    let fixture = ThumbnailFixture()
    let signaling = fixture.run()
    try await waitFor { fixture.sentThumbnails.count == 1 }

    // Locked for half a minute, with no tick in between, and the screen the same as before. The Go service dropped
    // the thumbnail when the host reported the lock, so the cards need it again.
    fixture.clock.now += .seconds(30)
    fixture.lock.isLocked = true
    try await waitFor { hostStates(in: fixture.connection.sent).last == [.screenLocked] }
    fixture.lock.isLocked = false
    try await waitFor(timeout: .seconds(1)) { fixture.sentThumbnails.count == 2 }
    #expect(fixture.sentThumbnails == [fixture.picture(1), fixture.picture(1)])
    let kinds = fixture.connection.sent.map(\.kind).filter { $0 == .hostState || $0 == .hostThumbnail }
    #expect(kinds == [.hostThumbnail, .hostState, .hostState, .hostThumbnail])

    fixture.connection.abort()
    await signaling.value
}
