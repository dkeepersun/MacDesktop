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
        #expect(performed == [.fullScreen, .disconnect])

        presentation.controlBar.hide()
        let hidden = try await Snapshot.contents(waitsForFocus: false) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 540)
        }
        #expect(!hidden.controls.contains { ["键盘捕获", "全屏", "断开会话"].contains($0.title) })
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

    /// The corner notice shows in a window too, not only in full screen.
    @Test func anUnstableNetworkShowsTheNoticeInAWindow() async throws {
        let fixture = ControllerFixture()
        defer { fixture.finish() }
        try await fixture.connect(hosts: [host])
        try await fixture.startSession(with: host)
        fixture.peer.onICEConnectivityChange?(.disconnected)
        try await waitUntil { fixture.controller.isNetworkUnstable }
        let presentation = SessionPresentation(defaults: fixture.defaults)
        #expect(!presentation.isFullScreen)
        let contents = try await Snapshot.contents(waitsForFocus: false) {
            sessionContent(fixture, presentation: presentation).frame(width: 960, height: 540)
        }
        #expect(contents.contains("网络不稳定"))
        fixture.peer.onICEConnectivityChange?(.restored)
    }

    private func sessionContent(_ fixture: ControllerFixture, presentation: SessionPresentation) -> some View {
        SessionWindowContent(controller: fixture.controller, video: WebRTCVideo(), presentation: presentation,
                             isApplicationActive: { true }, reconnectEnded: {}, closeWindow: {}) {
            Color.black
        } permissions: {
            EmptyView()
        }
    }

    private func sessionWindow(_ fixture: ControllerFixture, video: WebRTCVideo) -> SnapshotSessionWindow {
        let window = SnapshotSessionWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                                           controller: fixture.controller, defaults: fixture.defaults)
        window.isReleasedWhenClosed = false
        window.installContent(
            SessionWindowContent(controller: fixture.controller, video: video, presentation: window.presentation,
                                 isApplicationActive: { true }, reconnectEnded: {}, closeWindow: {}) {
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

    private static func statistics(seconds: Double) -> PeerStatistics {
        PeerStatistics(
            inboundVideo: .init(id: "video", timestampSeconds: seconds, framesPerSecond: 58,
                                framesDecoded: 58 * seconds, bytesReceived: 1_500_000 * seconds,
                                packetsReceived: 1_300 * seconds, packetsLost: 0),
            selectedCandidatePair: .init(localType: .host, remoteType: .host, roundTripTimeSeconds: 0.004)
        )
    }
}
