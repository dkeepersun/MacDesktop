import AppKit
@testable import ControllerCore
import Foundation
@testable import RemoteCore
import SwiftUI
import Testing
import TestSupport
import WebRTC

// DKS-545: the session window's control bar and overlays, checked off screen. Nothing here is ordered in.

extension SessionControlBar {
    /// Out, as after the pointer rested at the top of the picture.
    static var shown: Self {
        var bar = Self()
        let now = ContinuousClock.now
        bar.pointerMoved(.topEdge, at: now)
        bar.update(at: now + revealDelay)
        return bar
    }
}

@Suite(.serialized, .snapshotSuite) @MainActor struct SessionWindowControls {
    private let host = Device.host("书房的 Mac mini", id: "mini-1")

    /// A click on the bar, or a move or click that reaches the picture beneath it, stays here; hidden, the bar is not
    /// there and the same spot belongs to the host.
    @Test func theControlBarKeepsItsInputAndHiddenTakesNone() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        let video = try await ControllerSnapshots.pictureVideo()
        try await Snapshot.oneAtATime {
            let window = sessionWindow(fixture, video: video)
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            try await settle(content)
            let surface = try #require(Self.views(of: MouseSurface.self, in: content).first)
            let tracker = try #require(Self.views(of: SessionPointerTracker.PointerTracker.self, in: content).first)
            // Window coordinates, y up: 540 points of picture under a 960-point wide window.
            let onBar = CGPoint(x: 480, y: 540 - 20)
            let middle = CGPoint(x: 480, y: 270)
            @MainActor func sent() -> [InputMessage.Action] { fixture.peer.inputSent.map(\.action) }
            @MainActor func click(at point: CGPoint) throws {
                try surface.mouseDown(with: Self.mouse(.leftMouseDown, at: point, in: window))
                try surface.mouseUp(with: Self.mouse(.leftMouseUp, at: point, in: window))
            }

            // Hidden: nothing of the bar is in the window, and the click there goes to the host.
            #expect(!window.presentation.controlBar.isShown)
            #expect(Self.isPicture(content.hitTest(onBar), surface: surface))
            try click(at: onBar)
            let top = CGPoint(x: 0.5, y: 20.0 / 540)
            #expect(sent() == [.down(.left, 1, top), .up(.left, 1, top)])

            // The pointer passes the top edge: still hidden.
            tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: CGPoint(x: 480, y: 538), in: window))
            tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: middle, in: window))
            try await Task.sleep(for: SessionControlBar.revealDelay + .milliseconds(100))
            #expect(!window.presentation.controlBar.isShown)

            // It rests there: the bar comes out and takes the clicks on it.
            tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: CGPoint(x: 480, y: 538), in: window))
            try await waitUntil { window.presentation.controlBar.isShown }
            try await settle(content)
            #expect(!Self.isPicture(content.hitTest(onBar), surface: surface))
            // Whatever reaches the picture under it stays here too: clicks, moves and the wheel.
            let before = sent()
            try click(at: onBar)
            surface.mouseMoved(with: try Self.mouse(.mouseMoved, at: onBar, in: window))
            fixture.controller.displayFrame()
            #expect(sent() == before)
            // The rest of the picture is still the host's.
            try click(at: middle)
            #expect(sent() == before + [.down(.left, 1, CGPoint(x: 0.5, y: 0.5)), .up(.left, 1, CGPoint(x: 0.5, y: 0.5))])

            // On the bar it stays; it goes once the pointer left it a moment ago, and the spot is the host's again.
            tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: onBar, in: window))
            #expect(window.presentation.controlBar.deadline == nil)
            tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: middle, in: window))
            #expect(window.presentation.controlBar.deadline != nil)
            window.presentation.controlBar.update(at: .now + SessionControlBar.hideDelay)
            try await settle(content)
            #expect(!window.presentation.controlBar.isShown)
            #expect(Self.isPicture(content.hitTest(onBar), surface: surface))
            let hidden = sent()
            try click(at: onBar)
            #expect(sent() == hidden + [.down(.left, 1, top), .up(.left, 1, top)])
        }
    }

    /// The bar's items, and what they do: the same as the「会话」menu.
    @Test func theControlBarOffersTheSessionCommands() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        let presentation = SessionPresentation(defaults: fixture.defaults)
        presentation.controlBar = .shown
        var performed: [SessionLocalShortcut] = []
        presentation.perform = { performed.append($0) }
        let contents = try await Snapshot.contents(waitsForFocus: false,
                                                   pressing: [.button("全屏"), .button("断开会话")]) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 540)
        }
        #expect(contents.buttons.contains("全屏"))
        #expect(contents.buttons.contains("断开会话"))
        #expect(contents.controls.contains { $0.title == "键盘捕获" })
        #expect(contents.menus.contains("发送快捷键"))
        #expect(performed == [.fullScreen, .disconnect])

        // A narrow window shows only the icons; VoiceOver still reads each item's name (DKS-590).
        let narrow = try await Snapshot.contents(waitsForFocus: false) {
            sessionContent(fixture, presentation: presentation).frame(width: 360, height: 240)
        }
        #expect(narrow.menus.contains("发送快捷键"))
        // Only the icon, so narrower than with its title: the check above is about the icon-only menu.
        let wideMenu = try #require(contents.controls.first { $0.title == "发送快捷键" })
        let narrowMenu = try #require(narrow.controls.first { $0.title == "发送快捷键" })
        #expect(narrowMenu.frame.width < wideMenu.frame.width / 2)
        #expect(narrow.buttons.contains("全屏"))
        #expect(narrow.buttons.contains("断开会话"))
        #expect(narrow.controls.contains { $0.title == "键盘捕获" })

        presentation.controlBar.hide()
        let hidden = try await Snapshot.contents(waitsForFocus: false) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 540)
        }
        #expect(!hidden.controls.contains { ["键盘捕获", "发送快捷键", "全屏", "断开会话"].contains($0.title) })
    }

    /// The pointer that rested at the top edge and then left the window, or a window that stopped being key, does not
    /// bring the bar out a moment later: the way to the title bar or to another app passes the top edge (DKS-590).
    @Test func leavingTheWindowOrItsFocusDoesNotBringTheBarOut() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        let video = try await ControllerSnapshots.pictureVideo()
        try await Snapshot.oneAtATime {
            let window = sessionWindow(fixture, video: video)
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            try await settle(content)
            let tracker = try #require(Self.views(of: SessionPointerTracker.PointerTracker.self, in: content).first)
            let topEdge = CGPoint(x: 480, y: 538)
            @MainActor func rest() throws {
                tracker.mouseMoved(with: try Self.mouse(.mouseMoved, at: topEdge, in: window))
                #expect(window.presentation.controlBar.deadline != nil)
            }
            @MainActor func staysHidden(_ comment: Comment) async throws {
                #expect(window.presentation.controlBar.deadline == nil, comment)
                try await Task.sleep(for: SessionControlBar.revealDelay + .milliseconds(150))
                #expect(!window.presentation.controlBar.isShown, comment)
            }

            // Out of the window over the top edge, as on the way to the title bar.
            try rest()
            tracker.mouseExited(with: try Self.exit(at: CGPoint(x: 480, y: 541), in: window))
            try await staysHidden("指针移出窗口")

            // Another window or app takes the focus while the pointer rests there.
            try rest()
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            try await staysHidden("窗口失去焦点")

            // Resting there again still brings it out.
            try rest()
            try await waitUntil { window.presentation.controlBar.isShown }
        }
    }

    /// Going in or out of full screen, filling the current Space or in a Space of its own, puts the bar away at once
    /// (DKS-590). The windows are not key and never on screen: filling only sets the frame, and the Dock and the menu
    /// bar stay as they are.
    @Test func fullScreenPutsTheBarAway() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        @MainActor func putsTheBarAway(_ window: SessionWindow, _ comment: Comment, _ change: () -> Void) {
            window.presentation.controlBar = .shown
            change()
            #expect(!window.presentation.controlBar.isShown, comment)
        }

        let preferences = ControllerPreferences(defaults: fixture.defaults)
        preferences.fullScreenMode = .currentSpace
        let filling = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                                    controller: fixture.controller, defaults: fixture.defaults,
                                    preferences: preferences)
        defer { filling.close() }
        try #require(filling.screen != nil)
        putsTheBarAway(filling, "铺满当前桌面") { filling.perform(.fullScreen) }
        #expect(filling.fillsCurrentSpace)
        putsTheBarAway(filling, "退出铺满") { filling.perform(.fullScreen) }
        #expect(!filling.fillsCurrentSpace)

        // A Space of its own: AppKit tells the window before it moves in or out.
        let native = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                                   controller: fixture.controller, defaults: fixture.defaults)
        defer { native.close() }
        func note(_ name: Notification.Name) -> Notification { Notification(name: name, object: native) }
        putsTheBarAway(native, "进入原生全屏") { native.windowWillEnterFullScreen(note(NSWindow.willEnterFullScreenNotification)) }
        native.windowDidEnterFullScreen(note(NSWindow.didEnterFullScreenNotification))
        putsTheBarAway(native, "退出原生全屏") { native.windowWillExitFullScreen(note(NSWindow.willExitFullScreenNotification)) }
        native.windowDidExitFullScreen(note(NSWindow.didExitFullScreenNotification))
    }

    /// The session ends while the bar is out: it goes at once, so the next session starts without it (DKS-590).
    @Test func theSessionEndPutsTheBarAway() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        let video = try await ControllerSnapshots.pictureVideo()
        try await Snapshot.oneAtATime {
            let window = sessionWindow(fixture, video: video)
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            window.presentation.controlBar = .shown
            try await settle(content)
            await fixture.controller.disconnect()
            try await waitUntil { !fixture.controller.state.active }
            try await settle(content)
            #expect(!window.presentation.controlBar.isShown, "会话结束")
        }
    }

    /// DKS-601: a session window left `.idle` by a restore the host going offline interrupted says so and offers
    /// 「关闭窗口」 and 「重新连接」, disabled until the host is back, instead of a line of text. It is the end screen
    /// of every ended session, Return waiting `SessionEndOverlay.returnDelay` included; 「关闭窗口」 closes the window.
    @Test func aWindowLeftIdleOffersToCloseItAndReconnect() async throws {
        let fixture = ControllerFixture(resumeHostID: host.installationID)
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await waitUntil { fixture.controller.state == .connecting }
        await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostDisconnected)))
        await fixture.connection.deliver(SignalingMessage(.deviceList([
            .host(host.name, id: host.installationID, online: false),
        ])))
        try await waitUntil { fixture.controller.state == .idle }
        try await Snapshot.oneAtATime {
            Accessibility.enable()
            var closes = 0
            let window = sessionWindow(fixture, video: WebRTCVideo(), closeWindow: { closes += 1 })
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            try await settle(content)
            @MainActor func button(_ title: String) -> Accessibility.Control? {
                Accessibility.control(.button, title, in: content)
            }
            @MainActor func isEnabled(_ control: Accessibility.Control?) -> Bool? {
                control?.element.isAccessibilityEnabled?()
            }
            let texts = Accessibility.staticTexts(in: content).map(\.value)
            #expect(texts.contains("已断开（Mac mini 已离线，可能已休眠或断网）"))
            #expect(texts.contains("Mac mini 重新上线后才能重新连接。"))
            #expect(!texts.contains("无会话"))
            #expect(isEnabled(button("关闭窗口")) == true)
            #expect(isEnabled(button("重新连接")) == false)

            await fixture.connection.deliver(SignalingMessage(.deviceList([host])))
            try await waitUntil { fixture.controller.sessionEndScreen?.reconnect == .available }
            try await settle(content)
            #expect(isEnabled(button("重新连接")) == true)
            #expect(button("关闭窗口")?.element.accessibilityPerformPress?() == true)
            #expect(closes == 1)
        }
    }

    /// The statistics overlay starts with five figures; 「显示全部」 adds the rest, 「复制诊断信息」 stays.
    @Test func theStatisticsOverlayStartsWithTheSummary() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        fixture.peer.statistics = Self.statistics(seconds: 1)
        _ = await fixture.controller.sampleStatistics()
        fixture.peer.statistics = Self.statistics(seconds: 2)
        _ = await fixture.controller.sampleStatistics()
        let presentation = SessionPresentation(defaults: fixture.defaults)
        presentation.showsStatistics = true

        let summary = try await Snapshot.contents(waitsForFocus: false) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 540)
        }
        for label in ["网络往返延迟", "帧率", "码率", "丢包", "连接路径"] {
            #expect(summary.contains(label), "\(label)")
        }
        for label in ["分辨率", "输入回显平均", "画面优先", "画面延迟", "解码器"] {
            #expect(!summary.contains(label), "\(label)")
        }
        #expect(summary.buttons.contains("显示全部"))
        #expect(summary.buttons.contains("复制诊断信息"))

        let all = try await Snapshot.contents(waitsForFocus: false, pressing: [.button("显示全部")]) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 960)
        }
        #expect(presentation.showsAllStatistics)
        for label in ["网络往返延迟", "分辨率", "输入回显平均", "画面优先", "解码器"] {
            #expect(all.contains(label), "\(label)")
        }
        #expect(all.headings == ["画面延迟"])
        #expect(all.buttons.contains("收起"))
        #expect(all.buttons.contains("复制诊断信息"))
    }

    /// In the keyboard popover a switch says whether keys go to the host; the shortcut is written under it.
    @Test func theKeyboardPopoverHasASwitchForForwarding() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        #expect(fixture.controller.keyboardCaptureActive)
        let contents = try await Snapshot.contents(waitsForFocus: false) {
            ControllerPermissionRows(controller: fixture.controller, inSession: true, restartForKeyboardCapture: {})
                .padding(12)
                .frame(width: 320)
        }
        #expect(contents.checkBoxes == ["转发到主机"])
        #expect(contents.contains("也可以按 ⌃⌥⌘⎋ 切换"))
        // The switch is AppKit's: pressing it turns forwarding off, though it does not report the press as handled.
        let toggle = try #require(contents.controls.first { $0.is(.checkBox, named: "转发到主机") })
        _ = toggle.element.accessibilityPerformPress?()
        try await waitUntil { !fixture.controller.keyboardCaptureActive }
    }

    /// The corner notice shows in a window too, not only in full screen (DKS-545). DKS-595 keeps it together with the
    /// title's 「· 网络不稳定」 (DKS-498): while ICE is in its grace period both show at once, and both go when it
    /// recovers.
    @Test func anUnstableNetworkShowsTheCornerNoticeAndTheTitleSuffixTogether() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        try await Snapshot.oneAtATime {
            Accessibility.enable()
            var speech: [String] = []
            let window = sessionWindow(fixture, video: WebRTCVideo(), postAnnouncement: { speech.append($0) })
            defer { window.contentView = nil }
            #expect(!window.presentation.isFullScreen)
            let content = try #require(window.contentView)
            @MainActor func showsCornerNotice() -> Bool {
                Accessibility.staticTexts(in: content).contains { $0.value == "网络不稳定" }
            }
            try await settle(content)
            #expect(window.title == "书房的 Mac mini")
            #expect(!showsCornerNotice())
            #expect(speech.isEmpty)

            fixture.peer.onICEConnectivityChange?(.disconnected)
            try await waitUntil { fixture.controller.isNetworkUnstable && window.title == "书房的 Mac mini · 网络不稳定" }
            try await settle(content)
            #expect(showsCornerNotice())
            #expect(window.title == "书房的 Mac mini · 网络不稳定")
            #expect(speech == ["网络不稳定"])

            fixture.peer.onICEConnectivityChange?(.disconnected)
            window.presentation.fullScreenTopInset = 24
            try await settle(content)
            #expect(speech == ["网络不稳定"])

            fixture.peer.onICEConnectivityChange?(.restored)
            try await waitUntil { !fixture.controller.isNetworkUnstable && window.title == "书房的 Mac mini" }
            try await settle(content)
            #expect(!showsCornerNotice())
            #expect(speech == ["网络不稳定"])

            fixture.peer.onICEConnectivityChange?(.disconnected)
            try await waitUntil { fixture.controller.isNetworkUnstable }
            try await settle(content)
            #expect(speech == ["网络不稳定", "网络不稳定"])
        }
    }

    @Test(arguments: [false, true])
    func hostAccessibilityDenialIsAnnouncedOnce(rejectedBeforeOpening: Bool) async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try #require(await fixture.controller.requestSession(with: host))
        let rejection = SignalingMessage(.sessionRejected(reason: .hostAccessibilityMissing))
        if rejectedBeforeOpening {
            await fixture.connection.deliver(rejection)
            try await waitUntil { fixture.controller.state == .disconnected(.hostAccessibilityMissing) }
        }

        try await Snapshot.oneAtATime {
            var speech: [String] = []
            let window = sessionWindow(fixture, video: WebRTCVideo(), postAnnouncement: { speech.append($0) })
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            try await settle(content)
            if !rejectedBeforeOpening {
                #expect(speech.isEmpty)
                await fixture.connection.deliver(rejection)
                try await waitUntil { fixture.controller.state == .disconnected(.hostAccessibilityMissing) }
                try await settle(content)
            }
            let message = "主机缺少辅助功能权限。请在 Mac mini 上打开主机窗口授权。"
            #expect(speech == [message])

            await fixture.connection.deliver(rejection)
            try await settle(content)
            #expect(speech == [message])
        }
    }

    @Test func fileTransferProgressIdentifiesEachFile() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        let transfers = fixture.controller.transferPresentation
        let incomingID = UUID()
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "很长的季度报告文件-[修订版].key",
            transferredBytes: 20, totalBytes: 100, remainingSeconds: nil))))
        transfers.receive(.file(.progress(FileTransferProgress(
            id: incomingID, receiving: true, fileName: "",
            transferredBytes: 0, totalBytes: 100, remainingSeconds: nil))))
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "正在准备的文件夹",
            transferredBytes: 0, totalBytes: 0, remainingSeconds: nil))))
        try await Snapshot.oneAtATime {
            Accessibility.enable()
            let window = sessionWindow(fixture, video: WebRTCVideo())
            defer { window.contentView = nil }
            let content = try #require(window.contentView)
            try await settle(content)
            #expect(Accessibility.progressLabels(in: content) == ["正在发送 很长的季度报告文件-[修订版].key"])

            transfers.receive(.file(.progress(FileTransferProgress(
                id: incomingID, receiving: true, fileName: "截屏.png",
                transferredBytes: 50, totalBytes: 100, remainingSeconds: nil))))
            try await settle(content)
            #expect(Accessibility.progressLabels(in: content) == [
                "正在发送 很长的季度报告文件-[修订版].key", "正在接收 截屏.png",
            ])
        }
    }

    private func sessionContent(_ fixture: ControllerFixture, presentation: SessionPresentation) -> some View {
        SessionWindowContent(controller: fixture.controller, video: WebRTCVideo(), presentation: presentation,
                             isApplicationActive: { true }, closeWindow: {}) {
            Color.black
        } permissions: {
            EmptyView()
        }
    }

    private func sessionWindow(_ fixture: ControllerFixture, video: WebRTCVideo,
                               postAnnouncement: @escaping (String) -> Void = { _ in },
                               closeWindow: @escaping () -> Void = {}) -> SnapshotSessionWindow {
        let window = SnapshotSessionWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                                           controller: fixture.controller, defaults: fixture.defaults)
        window.isReleasedWhenClosed = false
        window.installContent(
            SessionWindowContent(controller: fixture.controller, video: video, presentation: window.presentation,
                                 isApplicationActive: { true }, closeWindow: closeWindow,
                                 postAnnouncement: postAnnouncement) {
                RemoteDesktopPicture()
            } permissions: {
                EmptyView()
            }
        )
        return window
    }

    private func settle(_ content: NSView) async throws {
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        content.layoutSubtreeIfNeeded()
    }

    /// Whether AppKit gives a click at this spot to the picture, which forwards it, and not to an overlay.
    private static func isPicture(_ view: NSView?, surface: MouseSurface) -> Bool {
        view.map { $0 === surface || $0.isDescendant(of: surface) } ?? false
    }

    private static func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        let own: [T] = (view as? T).map { [$0] } ?? []
        return own + view.subviews.flatMap { views(of: type, in: $0) }
    }

    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                        clickCount: type == .mouseMoved ? 0 : 1, pressure: 1))
    }

    private static func exit(at point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.enterExitEvent(with: .mouseExited, location: point, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                            trackingNumber: 0, userData: nil))
    }

    private static func statistics(seconds: Double) -> PeerStatistics {
        PeerStatistics(
            inboundVideo: .init(id: "video", timestampSeconds: seconds, framesPerSecond: 58,
                                framesDecoded: 58 * seconds, bytesReceived: 1_500_000 * seconds,
                                packetsReceived: 1_300 * seconds, packetsLost: 0),
            selectedCandidatePair: .init(localType: .host, remoteType: .host, roundTripTimeSeconds: 0.004)
        )
    }
}
