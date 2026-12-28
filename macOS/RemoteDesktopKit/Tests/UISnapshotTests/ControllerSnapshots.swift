import AppKit
@testable import ControllerCore
import Foundation
import ImageIO
import Network
@testable import RemoteCore
import SwiftUI
import Testing
import TestSupport
import WebRTC

// DKS-516: every screen of the controller, light and dark, rendered off screen with fake data.

/// The address the release build has built in. The test process has none, so the windows that show where the
/// controller registers get it as the typed address.
private let builtInAddress = "https://desktop.dkeepersun.com:9443"
/// An address the user typed on the sign-in form.
private let customAddress = "https://go.example.com:9443"
/// The session window's end screen makes its default button the default only after `SessionEndOverlay.returnDelay`
/// (DKS-543), so its snapshots wait longer than that.
private let endScreenSettle: Duration = .milliseconds(800)

@Suite(.serialized, .snapshotSuite) @MainActor struct ControllerSnapshots {
    // MARK: Sign-in window

    @Test func signInWindow() async throws {
        let blank = ControllerFixture(signedIn: false)
        try await Snapshot.take("controller-signin-1-blank", .window("登录")) { signIn(blank) }

        let working = ControllerFixture(signedIn: false, answer: .waits)
        Task { await working.account.signIn(email: snapshotEmail, password: "password") }
        try await waitUntil { working.account.isWorking }
        try await Snapshot.take("controller-signin-2-working", .window("登录")) { signIn(working) }

        let wrongPassword = ControllerFixture(signedIn: false, answer: .fails(.invalidCredentials))
        await wrongPassword.account.signIn(email: snapshotEmail, password: "wrong")
        try await Snapshot.take("controller-signin-3-wrong-password", .window("登录")) { signIn(wrongPassword) }

        let unreachable = ControllerFixture(signedIn: false, answer: .fails(.network("未能连接到服务器。")))
        await unreachable.account.signIn(email: snapshotEmail, password: "password")
        try await Snapshot.take("controller-signin-4-network-error", .window("登录")) { signIn(unreachable) }

        let revoked = ControllerFixture(signedIn: false)
        revoked.account.credentialRejected()
        try await Snapshot.take("controller-signin-5-credential-revoked", .window("登录")) { signIn(revoked) }

        // Signed in, registering with the device credential.
        let connecting = ControllerFixture(failures: [])
        connecting.controller.connect(to: snapshotServer)
        try await waitUntil { connecting.controller.startupPhase == .connecting }
        try await Snapshot.take("controller-signin-6-connecting", .window("登录")) { signIn(connecting) }
        connecting.finish()

        let timedOut = ControllerFixture(failures: [NWError.posix(.ETIMEDOUT)])
        timedOut.controller.connect(to: snapshotServer)
        try await waitUntil { timedOut.controller.startupPhase == .failed(.network(.timeout)) }
        try await Snapshot.take("controller-signin-7-unreachable", .window("登录")) { signIn(timedOut) }

        let outdated = ControllerFixture(failures: [SignalingExit.upgradeRequired(minimumAppVersion: "0.9")])
        outdated.controller.connect(to: snapshotServer)
        try await waitUntil { if case .failed = outdated.controller.startupPhase { true } else { false } }
        try await Snapshot.take("controller-signin-8-refused", .window("登录")) { signIn(outdated) }

        try await Snapshot.take("controller-signin-9-server-address-sheet") {
            ServerAddressSettings(controller: blank.controller, serverAddress: "", save: { _ in }, cancel: {})
                .frame(width: 440)
        }

        // An address the user typed stays in sight while the address is collapsed (DKS-542).
        let custom = ControllerFixture(signedIn: false)
        try await Snapshot.take("controller-signin-10-custom-address", .window("登录")) {
            signIn(custom, serverAddress: customAddress)
        }
    }

    /// The sign-in form (DKS-542): bordered fields with placeholders, the focus in the email field, and the Go service
    /// address behind a button, with an address the user typed shown above it.
    @Test func signInFormFieldsAndServerAddress() async throws {
        let blank = ControllerFixture(signedIn: false)
        let collapsed = try await Snapshot.contents { signIn(blank, serverAddress: "") }
        #expect(collapsed.fields == [
            .init(label: "邮箱", placeholder: "name@example.com", value: ""),
            .init(label: "密码", placeholder: "必填", value: ""),
        ])
        #expect(collapsed.focusedPlaceholder == "name@example.com")
        #expect(collapsed.buttons.contains("修改 Go 服务地址…"))
        #expect(!collapsed.texts.contains { $0.value.hasPrefix("Go 服务：") })

        let custom = try await Snapshot.contents { signIn(blank, serverAddress: " \(customAddress) ") }
        #expect(custom.fields.map(\.label) == ["邮箱", "密码"])
        #expect(custom.contains("Go 服务：\(customAddress)"))

        let wrongPassword = ControllerFixture(signedIn: false, answer: .fails(.invalidCredentials))
        await wrongPassword.account.signIn(email: snapshotEmail, password: "wrong")
        let failed = try await Snapshot.contents { signIn(wrongPassword, serverAddress: "") }
        // Between the explanation and the fields. Accessibility frames count y upwards.
        let explanation = try #require(failed.text("登录后才能看到并连接同一账号下的主机。"))
        let reason = try #require(failed.text("邮箱或密码不对。没有账号请联系管理员开通。"))
        let email = try #require(failed.fields.first)
        #expect(explanation.frame.minY >= reason.frame.maxY && reason.frame.minY >= email.frame.maxY)
    }

    private func signIn(_ fixture: ControllerFixture, serverAddress: String? = nil) -> some View {
        // Once signed in, the window shows where it registers: the built-in address stands in for the release's.
        let address = serverAddress ?? (fixture.account.credential == nil ? "" : builtInAddress)
        return ControllerSignInWindow(controller: fixture.controller, account: fixture.account, updates: .snapshot(),
                                      serverAddress: address, saveServerAddress: { _ in })
    }

    /// DKS-577: the Go service closed the registration itself (1011), so the window does not say to check the network.
    @Test func signInWindowWhenTheGoServiceFails() async throws {
        let failed = ControllerFixture(failures: [
            SignalingCloseError(reason: "could not save device registration", code: .protocolCode(.internalServerError)),
        ])
        failed.controller.connect(to: snapshotServer)
        try await waitUntil { if case .failed = failed.controller.startupPhase { true } else { false } }
        try await Snapshot.take("controller-signin-10-go-service-error", .window("登录")) { signIn(failed) }
        failed.finish()
    }

    /// The next steps the sign-in window offers while it registers and after that failed (DKS-543).
    @Test func signInWindowNextSteps() async throws {
        let connecting = ControllerFixture(failures: [])
        connecting.controller.connect(to: snapshotServer)
        try await waitUntil { connecting.controller.startupPhase == .connecting }
        let registering = try await Snapshot.contents { signIn(connecting) }
        #expect(registering.buttons.contains("修改 Go 服务地址…"))
        #expect(registering.buttons.contains("退出登录"))
        connecting.finish()

        // The explanation does not repeat the title.
        let timedOut = ControllerFixture(failures: [NWError.posix(.ETIMEDOUT)])
        timedOut.controller.connect(to: snapshotServer)
        try await waitUntil { timedOut.controller.startupPhase == .failed(.network(.timeout)) }
        let unreachable = try await Snapshot.contents { signIn(timedOut) }
        #expect(unreachable.contains("连不上 Go 服务"))
        #expect(unreachable.contains("请检查本机网络（连接超时）。控制端会自动重试。"))
        #expect(unreachable.buttons.contains("重试"))
        #expect(!unreachable.buttons.contains("检查更新…"))

        let outdated = ControllerFixture(failures: [SignalingExit.upgradeRequired(minimumAppVersion: "0.9")])
        outdated.controller.connect(to: snapshotServer)
        try await waitUntil { if case .failed = outdated.controller.startupPhase { true } else { false } }
        let refused = try await Snapshot.contents { signIn(outdated) }
        #expect(refused.contains("需要更新控制端"))
        // Both buttons, 「检查更新…」 last: the default button sits on the right.
        let buttons = refused.buttons.filter { ["重试", "检查更新…"].contains($0) }
        #expect(buttons == ["重试", "检查更新…"])
    }

    // MARK: Main window

    static let hosts: [Device] = [
        .host("书房的 Mac mini", id: "mini-1"),
        .host("客厅 Mac mini", id: "mini-2", status: [.localUserActive]),
        .host("办公室 Mac mini", id: "mini-3", status: [.screenLocked]),
        .host("机房 Mac mini（新装）", id: "mini-4", status: [.screenRecordingMissing, .accessibilityMissing]),
        .host("设计组 Mac mini", id: "mini-5", status: [.inSession],
              inUseBy: DeviceReference(name: "小王的 MacBook Air", installationID: "other-controller")),
        .host("旧 Mac mini", id: "mini-6", online: false),
        .host("会议室 Mac mini", id: "mini-7", status: [.updating]),
        .host("老张的 Mac mini", id: "shared-1", shared: true),
    ]

    private static var history: [String: (online: Date?, connected: Date?)] {
        let now = Date()
        return [
            "mini-1": (now, now.addingTimeInterval(-3_600 * 20)),
            "mini-6": (now.addingTimeInterval(-3 * 86_400), now.addingTimeInterval(-5 * 86_400)),
        ]
    }

    @Test func mainWindow() async throws {
        let empty = ControllerFixture()
        try await empty.connect(hosts: [])
        try await Snapshot.take("controller-main-1-no-hosts", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 420)) { main(empty) }
        empty.finish()

        let one = ControllerFixture(history: Self.history)
        try await one.connect(hosts: [Self.hosts[0]])
        try await Snapshot.take("controller-main-2-one-online", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 520)) { main(one) }
        one.finish()

        let many = ControllerFixture(history: Self.history)
        try await many.connect(hosts: Self.hosts)
        try await Snapshot.take("controller-main-3-many-hosts", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 760)) { main(many) }
        // DKS-544: the smallest window still shows a whole card under the toolbar, above the status bar.
        try await Snapshot.take("controller-main-4-minimum-size", .window("控制端", resizable: true),
                                size: ControllerMainWindow.minimumSize, knownCutShort: ["已连接 Go 服务"]) { main(many) }
        // DKS-544: a wide window puts more cards in a row, each row as tall as its tallest card.
        try await Snapshot.take("controller-main-12-wide", .window("控制端", resizable: true),
                                size: CGSize(width: 1320, height: 820)) { main(many) }
        many.finish()

        // DKS-544: two hosts in a wide window sit together in the middle, not in the left corner.
        let few = ControllerFixture(history: Self.history)
        try await few.connect(hosts: [Self.hosts[0], Self.hosts[7]])
        try await Snapshot.take("controller-main-13-few-hosts-wide", .window("控制端", resizable: true),
                                size: CGSize(width: 1100, height: 520)) { main(few) }
        few.finish()

        // Lost the Go service after the main window opened, and accessibility not granted.
        let offline = ControllerFixture(accessibilityGranted: false, history: Self.history)
        try await offline.connect(hosts: Array(Self.hosts.prefix(2)))
        offline.connection.finish()
        try await waitUntil { if case .connected = offline.controller.serverStatus { false } else { true } }
        try await Snapshot.take("controller-main-5-offline-and-permissions", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 560)) { main(offline) }
        offline.finish()

        // DKS-544: the stale list with every kind of card greyed out, an offline host among them, at the
        // smallest width.
        let stale = ControllerFixture(history: Self.history)
        try await stale.connect(hosts: Self.hosts)
        stale.connection.finish()
        try await waitUntil { stale.controller.listedHostsAreStale }
        try await Snapshot.take("controller-main-14-stale-narrow", .window("控制端", resizable: true),
                                size: CGSize(width: 360, height: 760), knownCutShort: ["正在重新连接 Go 服务"]) {
            main(stale)
        }
        stale.finish()

        try await Snapshot.take("controller-main-6-add-share-code-sheet") { AddShareCodeSheet(add: { _ in }) }

        // Screen thumbnails on the cards (DKS-515): a picture, none yet, locked, offline.
        let thumbnails = ControllerFixture(history: Self.history)
        let cards = [Self.hosts[0], Self.hosts[1], Self.hosts[2], Self.hosts[5]]
        try await thumbnails.connect(hosts: cards)
        await thumbnails.connection.deliver(SignalingMessage(.hostThumbnails([
            HostThumbnailNotice(hostInstallationID: "mini-1", update: .image(try fakeScreenThumbnail())),
        ])))
        try await waitUntil {
            if case .thumbnail = thumbnails.controller.hostPreview(for: cards[0]) { true } else { false }
        }
        try await Snapshot.take("controller-main-7-thumbnails", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 900)) {
            main(thumbnails)
        }
        thumbnails.finish()

        // DKS-543: what 「如何添加主机」 and a card's 「详情」 open, and a main window that has no host list yet.
        try await Snapshot.take("controller-main-8-adding-hosts-help") { AddingHostsHelp() }
        let details = ControllerFixture()
        try await details.connect(hosts: [Self.hosts[3]])
        try await Snapshot.take("controller-main-9-host-details") {
            HostStatusDetailsList(status: details.controller.hostCardStatus(for: Self.hosts[3]))
        }
        details.finish()
        let waiting = ControllerFixture(failures: [])
        waiting.controller.connect(to: snapshotServer)
        try await waitUntil { !waiting.connections.isEmpty }
        try await Snapshot.take("controller-main-10-waiting-for-go-service", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 420)) { main(waiting) }
        waiting.finish()
    }

    /// DKS-543: a lost Go service keeps the hosts, greyed out, instead of 「暂无主机」; only an empty list says none.
    @Test func mainWindowEmptyAndDisconnectedStates() async throws {
        let empty = ControllerFixture()
        try await empty.connect(hosts: [])
        let none = try await Snapshot.contents { main(empty) }
        #expect(none.contains("暂无主机"))
        #expect(none.buttons.contains("如何添加主机"))
        #expect(!none.buttons.contains("打开设置"))
        empty.finish()

        let offline = ControllerFixture()
        try await offline.connect(hosts: Array(Self.hosts.prefix(2)))
        offline.connection.finish()
        try await waitUntil { offline.controller.listedHostsAreStale }
        let kept = try await Snapshot.contents { main(offline) }
        #expect(!kept.contains("暂无主机"))
        #expect(kept.contains("书房的 Mac mini") && kept.contains("客厅 Mac mini"))
        #expect(kept.texts.contains { $0.value.hasPrefix("正在重新连接 Go 服务…") })
        // Confirmed 「移除」 after the connection went: the window says why nothing happened.
        offline.controller.removeSharedHost(Self.hosts[7])
        let notRemoved = try await Snapshot.contents { main(offline) }
        #expect(notRemoved.contains("连上 Go 服务后才能移除别人分享的主机。"))
        try await Snapshot.take("controller-main-11-not-removed-offline", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 520)) { main(offline) }
        offline.finish()

        // One short sentence on the card, the rest behind 「详情」.
        let locked = ControllerFixture()
        try await locked.connect(hosts: [Self.hosts[2]])
        let card = try await Snapshot.contents { main(locked) }
        #expect(card.contains("要有人在 Mac mini 上解锁。"))
        #expect(!card.texts.contains { $0.value.contains("系统设置") })
        #expect(card.buttons.contains("办公室 Mac mini 的状态详情"))
        locked.finish()
    }

    /// DKS-544: the hosts are what the window is about. Nothing above them while all is well, 「+」 in the toolbar,
    /// the Go service and the account at the bottom; tidy cards with one 「连接」 each.
    @Test func mainWindowPutsTheHostsFirst() async throws {
        let many = ControllerFixture(history: Self.history)
        try await many.connect(hosts: Self.hosts)
        let window = try await Snapshot.contents(waitsForFocus: false) {
            main(many).frame(width: 660, height: 1500)
        }
        // D1: no permission row while everything is granted, the share code in the toolbar, the rest at the bottom.
        #expect(!window.texts.contains { $0.value.hasPrefix("权限") })
        #expect(window.toolbarItems == ["用分享码添加主机…"])
        #expect(!window.buttons.contains("用分享码添加主机…"))
        #expect(window.contains("已连接 Go 服务（desktop.example.com）"))
        #expect(window.menus.contains(snapshotEmail))
        #expect(!window.buttons.contains("退出登录"))
        // D4: a shared host keeps only 「连接」 on the card; 「移除…」 is in its 「…」.
        #expect(window.buttons.contains("连接 老张的 Mac mini"))
        #expect(window.buttons.contains("老张的 Mac mini 的更多操作"))
        #expect(!window.buttons.contains("移除别人分享的 老张的 Mac mini"))
        // D5: the controller using the host is named first.
        #expect(window.contains("小王的 MacBook Air 正在使用"))
        // D6: no 「连接」 for an offline host.
        #expect(!window.buttons.contains("连接 旧 Mac mini"))
        #expect(window.buttons.contains("连接 会议室 Mac mini"))
        // D3: two columns at this width; the cards of a row are as tall as each other, so their 「连接」 line up.
        for (left, right) in [(0, 1), (2, 3), (6, 7)] {
            let leftButton = try #require(window.button("连接 \(Self.hosts[left].name)"))
            let rightButton = try #require(window.button("连接 \(Self.hosts[right].name)"))
            #expect(leftButton.frame.minY == rightButton.frame.minY, "\(Self.hosts[left].name)")
            #expect(leftButton.frame.minX < rightButton.frame.minX)
        }
        many.finish()

        // A list kept from a lost connection: an offline host still has a disabled 「连接」, as nobody knows now.
        let stale = ControllerFixture()
        try await stale.connect(hosts: [Self.hosts[5]])
        stale.connection.finish()
        try await waitUntil { stale.controller.listedHostsAreStale }
        let kept = try await Snapshot.contents(waitsForFocus: false) { main(stale) }
        #expect(kept.buttons.contains("连接 旧 Mac mini"))
        #expect(kept.contains("状态未知"))
        stale.finish()
    }

    /// DKS-544 D1, D8: a permission that needs attention is a banner; at first it offers only 「授权」, and
    /// 「重置并重新授权」 once authorizing did not take effect.
    @Test func permissionBannerOffersTheResetOnlyAfterAuthorizing() async throws {
        let fixture = ControllerFixture(accessibilityGranted: false)
        try await fixture.connect(hosts: [Self.hosts[0]])
        let first = try await Snapshot.contents(waitsForFocus: false) { main(fixture) }
        #expect(first.contains("权限需要处理"))
        #expect(first.buttons.contains("授权辅助功能"))
        #expect(!first.buttons.contains("重置并重新授权辅助功能"))

        fixture.controller.requestAccessibility()
        let again = try await Snapshot.contents(waitsForFocus: false) { main(fixture) }
        #expect(again.buttons.contains("授权辅助功能"))
        #expect(again.buttons.contains("重置并重新授权辅助功能"))
        try await Snapshot.take("controller-main-15-permission-after-authorizing", .window("控制端", resizable: true),
                                size: CGSize(width: 660, height: 560)) { main(fixture) }
        fixture.finish()
    }

    /// A made-up desktop, drawn here: the snapshots never capture a real screen.
    private func fakeScreenThumbnail() throws -> HostThumbnail {
        let (width, height) = (320, 200)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.20, green: 0.38, blue: 0.62, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 8, width: width, height: 8))
        for (x, y, w, h) in [(24, 36, 170, 120), (130, 60, 160, 110)] {
            context.setFillColor(CGColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1))
            context.fill(CGRect(x: x, y: y, width: w, height: h))
            context.setFillColor(CGColor(srgbRed: 0.85, green: 0.85, blue: 0.87, alpha: 1))
            context.fill(CGRect(x: x, y: y + h - 12, width: w, height: 12))
        }
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return HostThumbnail(jpeg: data as Data, capturedAt: Date(), width: width, height: height)
    }

    private func main(_ fixture: ControllerFixture) -> some View {
        ControllerMainWindow(controller: fixture.controller, account: fixture.account, connect: { _ in },
                             restartForKeyboardCapture: {})
    }

    // MARK: Settings window

    @Test func settingsWindow() async throws {
        let fixture = ControllerFixture()
        try await fixture.connect(hosts: [])
        let preferences = ControllerPreferences(defaults: fixture.defaults)
        preferences.session.keyRemaps = Self.keyRemaps
        for (index, pane) in ControllerSettingsPane.allCases.enumerated() {
            let slug = switch pane {
            case .general: "general"
            case .keyboardAndMouse: "keyboard-mouse"
            case .picture: "picture"
            case .filesAndClipboard: "files-clipboard"
            case .accountAndServer: "account-go-service"
            }
            try await Snapshot.take("controller-settings-\(index + 1)-\(slug)", window: { _ in
                settingsWindow(selecting: index) { settingsPane($0, fixture, preferences) }
            })
        }

        let signedOut = ControllerFixture(signedIn: false)
        try await Snapshot.take("controller-settings-6-before-sign-in", .window("设置")) {
            ServerAddressSettings(controller: signedOut.controller, serverAddress: "", save: { _ in })
                .frame(width: 440)
        }

        // No mappings yet (DKS-546).
        let empty = ControllerPreferences(defaults: fixture.defaults)
        empty.session.keyRemaps = []
        try await Snapshot.take("controller-settings-7-key-mapping-empty", window: { _ in
            settingsWindow(selecting: 1) { settingsPane($0, fixture, empty) }
        })

        // 「修改…」 in 「账号与 Go 服务」 opens the sign-in window's sheet, with its own note (DKS-546).
        try await Snapshot.take("controller-settings-8-server-address-sheet") {
            ServerAddressSettings(controller: fixture.controller, serverAddress: customAddress,
                                  note: AccountServerSettings.serverAddressNote, save: { _ in }, cancel: {})
                .frame(width: 440)
        }
        try await Snapshot.take("controller-settings-9-custom-address", window: { _ in
            settingsWindow(selecting: 4) { settingsPane($0, fixture, preferences, serverAddress: customAddress) }
        })
        fixture.finish()
    }

    /// Three mappings, the second one off (DKS-546).
    private static let keyRemaps = [
        KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowLeft")),
        KeyRemap(isEnabled: false, local: KeyChord(.option, "ArrowRight"), remote: KeyChord(.command, "ArrowRight")),
        KeyRemap(local: KeyChord(.command, "KeyQ"), remote: KeyChord([.control, .shift], "KeyQ")),
    ]

    private func settingsPane(
        _ pane: ControllerSettingsPane, _ fixture: ControllerFixture, _ preferences: ControllerPreferences,
        serverAddress: String = ""
    ) -> AnyView {
        switch pane {
        case .general:
            AnyView(GeneralSettingsPane(controller: fixture.controller, preferences: preferences, rename: { _ in }))
        case .keyboardAndMouse:
            AnyView(KeyboardMouseSettingsPane(controller: fixture.controller, preferences: preferences))
        case .picture: AnyView(PictureSettingsPane(controller: fixture.controller, preferences: preferences))
        case .filesAndClipboard:
            AnyView(FilesClipboardSettingsPane(controller: fixture.controller, preferences: preferences))
        case .accountAndServer:
            AnyView(AccountServerSettings(serverAddress: serverAddress, controller: fixture.controller,
                                          account: fixture.account, saveServerAddress: { _ in },
                                          builtInAddress: builtInAddress))
        }
    }

    /// What the settings panes hold beyond the picture (DKS-546): the name in 「通用」 and no 「保存」 for it, the address
    /// behind 「修改…」, the receiving folder by name, and the key mapping as a table.
    @Test func settingsPanesGroupTheirSettings() async throws {
        let fixture = ControllerFixture()
        try await fixture.connect(hosts: [])
        defer { fixture.finish() }
        let preferences = ControllerPreferences(defaults: fixture.defaults)
        preferences.session.keyRemaps = Self.keyRemaps

        // 「这台 Mac」 first, then 「全屏」 with 「全屏方式」 in it.
        let general = try await Snapshot.contents(waitsForFocus: false) { pane(.general, fixture, preferences) }
        #expect(general.headings == ["这台 Mac", "全屏", "会话"])
        #expect(general.fields.map(\.value) == [fixture.controller.name])
        let name = try #require(general.text("控制端名称"))
        let mode = try #require(general.text("全屏方式"))
        let hidesDock = try #require(general.text("全屏时隐藏程序坞"))
        // Accessibility frames count y upwards.
        #expect(name.frame.minY > mode.frame.maxY && mode.frame.minY > hidesDock.frame.maxY)
        // DKS-592: the title bar slides out only in system full screen; the note says which mode each sentence is
        // about, in the picker's words.
        for note in GeneralSettingsPane.fullScreenNotes { #expect(general.contains(note)) }
        let titleBarNotes = GeneralSettingsPane.fullScreenNotes.filter { $0.contains("标题栏") }
        #expect(titleBarNotes.count == 2)
        #expect(titleBarNotes.contains { $0.contains("系统全屏") && $0.contains("会出现标题栏") })
        #expect(titleBarNotes.contains { $0.contains("在当前空间铺满屏幕") && $0.contains("不显示标题栏") })

        let account = try await Snapshot.contents(waitsForFocus: false) {
            pane(.accountAndServer, fixture, preferences)
        }
        #expect(account.headings == ["账号", "Go 服务"])
        #expect(account.fields.isEmpty)
        #expect(account.buttons.contains("修改…") && !account.buttons.contains("保存"))
        #expect(account.contains("\(builtInAddress)（内置地址）"))
        let custom = try await Snapshot.contents(waitsForFocus: false) {
            pane(.accountAndServer, fixture, preferences, serverAddress: " \(customAddress) ")
        }
        #expect(custom.contains(customAddress))

        let files = try await Snapshot.contents(waitsForFocus: false) {
            pane(.filesAndClipboard, fixture, preferences)
        }
        let standard = LocalReceivingFolder.standard(for: .controller).directory
        #expect(files.contains(standard.lastPathComponent))
        let parent = standard.deletingLastPathComponent().path(percentEncoded: false)
        #expect(!files.texts.contains { $0.value.contains(parent) })

        let keyboard = try await Snapshot.contents(waitsForFocus: false) {
            pane(.keyboardAndMouse, fixture, preferences)
        }
        #expect(keyboard.tables.map(\.columns) == [["启用", "本机按键", "发给主机", "删除"]])
        #expect(keyboard.tables.map(\.rows) == [Self.keyRemaps.count])
        #expect(["添加映射", "删除选中的映射", "恢复默认"].allSatisfy(keyboard.buttons.contains))
        #expect(!keyboard.contains("没有映射"))

        let empty = ControllerPreferences(defaults: MemoryDefaults())
        let noMappings = try await Snapshot.contents(waitsForFocus: false) {
            pane(.keyboardAndMouse, fixture, empty)
        }
        #expect(noMappings.tables.map(\.rows) == [0])
        #expect(noMappings.contains("没有映射"))
    }

    /// The key mapping table's controls change the saved mappings as the rows did before DKS-546: 「+」 adds ⌥← → ⌘←,
    /// 「−」 removes the selected row, a row's own button removes it, the checkbox turns it off, a modifier button
    /// adds that modifier, 「恢复默认」 leaves none. Pressed through the accessibility tree.
    @Test func keyMappingTableEditsTheSavedMappings() async throws {
        let fixture = ControllerFixture()
        try await fixture.connect(hosts: [])
        defer { fixture.finish() }
        let defaults = MemoryDefaults()
        let preferences = ControllerPreferences(defaults: defaults)
        func table(_ presses: [Snapshot.Press]) async throws {
            _ = try await Snapshot.contents(waitsForFocus: false, pressing: presses) {
                pane(.keyboardAndMouse, fixture, preferences)
            }
            // Saved as soon as it changed.
            #expect(ControllerPreferences(defaults: defaults).session.keyRemaps == preferences.session.keyRemaps)
        }
        let added = (KeyChord(.option, "ArrowLeft"), KeyChord(.command, "ArrowLeft"))

        // The second 「+」 selects the second row, and 「−」 removes only that one.
        try await table([.button("添加映射"), .button("添加映射"), .button("删除选中的映射")])
        let first = try #require(preferences.session.keyRemaps.first)
        #expect(preferences.session.keyRemaps.count == 1)
        #expect(first.isEnabled && first.local == added.0 && first.remote == added.1)

        preferences.session.keyRemaps = Self.keyRemaps
        try await table([.checkBox("启用")])
        #expect(preferences.session.keyRemaps.map(\.isEnabled) == [false, false, true])
        #expect(preferences.session.keyRemaps.map(\.local) == Self.keyRemaps.map(\.local))

        preferences.session.keyRemaps = Self.keyRemaps
        let modifiers = try await Snapshot.contents(waitsForFocus: false) {
            pane(.keyboardAndMouse, fixture, preferences)
        }
        for name in ["Control", "Option", "Shift", "Command"] {
            #expect(modifiers.controls.filter { $0.is(.checkBox, named: name) }.count == Self.keyRemaps.count * 2)
        }
        try await table([.checkBox("Command")])
        #expect(preferences.session.keyRemaps.first?.local == KeyChord([.option, .command], "ArrowLeft"))
        #expect(Array(preferences.session.keyRemaps.dropFirst()) == Array(Self.keyRemaps.dropFirst()))

        preferences.session.keyRemaps = Self.keyRemaps
        try await table([.button("删除这一行")])
        #expect(preferences.session.keyRemaps == Array(Self.keyRemaps.dropFirst()))

        try await table([.button("恢复默认")])
        #expect(preferences.session.keyRemaps.isEmpty)
    }

    /// The controller name saves only when editing ends (DKS-546): typing alone saves nothing, Return saves, Esc
    /// puts the saved name back, the field losing the focus saves, the settings window closing saves, an emptied
    /// field saves nothing. Typed into the field the settings window focuses on opening, as the field editor gets it.
    @Test func controllerNameSavesOnlyWhenEditingEnds() async throws {
        let fixture = ControllerFixture()
        try await fixture.connect(hosts: [])
        defer { fixture.finish() }
        let original = fixture.controller.name
        var saved: [String] = []
        let preferences = ControllerPreferences(defaults: MemoryDefaults())
        let window = settingsWindow(selecting: 0) { pane in
            guard pane == .general else { return settingsPane(pane, fixture, preferences) }
            // Like the app: the saved name is the engine's, which the field shows.
            return AnyView(GeneralSettingsPane(controller: fixture.controller, preferences: preferences) {
                saved.append($0)
                fixture.controller.name = $0
            })
        }
        defer { window.contentViewController = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        func editor() async throws -> NSTextView {
            for _ in 0..<200 {
                if let editor = window.firstResponder as? NSTextView, editor.delegate is NSTextField { return editor }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw CancellationError()
        }
        func settle() async throws {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        func field() async throws -> String { try #require(try await editor().delegate as? NSTextField).stringValue }
        func type(_ text: String) async throws {
            let editor = try await editor()
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle()
        }

        // The window opens with the name selected; a stray key replaces it in the field only.
        try await type("x")
        #expect(saved.isEmpty)
        #expect(try await field() == "x")
        // Esc: the saved name again, and nothing saved when editing then ends.
        try await editor().doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await settle()
        #expect(try await field() == original)
        try await type("  新名字 ")
        #expect(saved.isEmpty)
        try await editor().doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle()
        #expect(saved == ["新名字"])

        // Losing the focus saves; an emptied field does not, and gets the name back.
        let nameField = try #require(try await editor().delegate as? NSTextField)
        try await type("第二个名字")
        window.makeFirstResponder(nil)
        try await settle()
        #expect(saved == ["新名字", "第二个名字"])
        window.makeFirstResponder(nameField)
        try await type("")
        window.makeFirstResponder(nil)
        try await settle()
        #expect(saved == ["新名字", "第二个名字"])
        #expect(nameField.stringValue == "第二个名字")

        // Closing the settings window saves what was typed.
        window.makeFirstResponder(nameField)
        try await type("第三个名字")
        window.contentViewController = nil
        try await settle()
        #expect(saved == ["新名字", "第二个名字", "第三个名字"])
    }

    private func pane(
        _ pane: ControllerSettingsPane, _ fixture: ControllerFixture, _ preferences: ControllerPreferences,
        serverAddress: String = ""
    ) -> some View {
        settingsPane(pane, fixture, preferences, serverAddress: serverAddress)
            .frame(width: 560)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The settings scene: SwiftUI turns the panes into the toolbar of an `NSTabViewController`.
    private func settingsWindow(selecting index: Int, pane: (ControllerSettingsPane) -> AnyView) -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for item in ControllerSettingsPane.allCases {
            let hosting = NSHostingController(rootView: pane(item)
                .frame(width: 560)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.controlActiveState, .key))
            hosting.sizingOptions = .preferredContentSize
            let tab = NSTabViewItem(viewController: hosting)
            tab.label = item.title
            tab.image = NSImage(systemSymbolName: item.systemImage, accessibilityDescription: nil)
            tabs.addTabViewItem(tab)
        }
        tabs.selectedTabViewItemIndex = index
        let window = SnapshotWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.title = ControllerSettingsPane.allCases[index].title
        return window
    }

    // MARK: Session window

    @Test func sessionWindow() async throws {
        let host = Self.hosts[0]
        let fixture = ControllerFixture(history: Self.history)
        try await fixture.connect(hosts: Self.hosts)
        try await fixture.startSession(with: host)
        let video = try await Self.pictureVideo()

        try await Snapshot.take("controller-session-01-picture", window: { sessionWindow(fixture, video: video, $0) })

        fixture.peer.statistics = Self.statistics(seconds: 1)
        _ = await fixture.controller.sampleStatistics()
        fixture.peer.statistics = Self.statistics(seconds: 2)
        _ = await fixture.controller.sampleStatistics()
        // DKS-545: the five figures the admin console also shows, and the rest after 「显示全部」.
        try await Snapshot.take("controller-session-02-statistics", window: {
            let window = sessionWindow(fixture, video: video, $0)
            window.presentation.showsStatistics = true
            return window
        })
        try await Snapshot.take("controller-session-14-statistics-all", window: {
            let window = sessionWindow(fixture, video: video, $0)
            window.presentation.showsStatistics = true
            window.presentation.showsAllStatistics = true
            return window
        })

        // DKS-545: the control bar, out after the pointer rested at the top of the picture.
        try await Snapshot.take("controller-session-15-control-bar", window: {
            let window = sessionWindow(fixture, video: video, $0)
            window.presentation.controlBar = .shown
            return window
        })
        // A narrow window shows only the icons.
        try await Snapshot.take("controller-session-16-control-bar-narrow", window: {
            let window = sessionWindow(fixture, video: video, $0, size: CGSize(width: 360, height: 240))
            window.presentation.controlBar = .shown
            return window
        })

        try await Snapshot.take("controller-session-03-keyboard-popover") {
            ControllerPermissionRows(controller: fixture.controller, inSession: true, restartForKeyboardCapture: {})
                .padding(12)
                .frame(width: 320)
        }

        fixture.peer.onICEConnectivityChange?(.disconnected)
        fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil, displayChange: .display)))
        try await waitUntil { fixture.controller.isNetworkUnstable && fixture.controller.hostDisplayChange != nil }
        try await Snapshot.take("controller-session-04-network-unstable", window: { sessionWindow(fixture, video: video, $0) })
        fixture.peer.onICEConnectivityChange?(.restored)

        fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: .screenLocked)))
        try await waitUntil { fixture.controller.hostCaptureInterruption != nil }
        try await Snapshot.take("controller-session-05-host-locked", window: { sessionWindow(fixture, video: video, $0) })
        fixture.peer.onInput?(.hostCaptureStatus(HostCaptureStatus(interruption: nil)))

        // File transfer: two files on their way, then a file dragged over the window.
        let presentation = fixture.controller.transferPresentation
        presentation.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "季度报告-最终版（修订 3）.key", transferredBytes: 612_000_000,
            totalBytes: 1_480_000_000, remainingSeconds: 95))))
        presentation.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: true, fileName: "截屏 2026-11-30 15.42.18.png", transferredBytes: 2_100_000,
            totalBytes: 4_800_000, remainingSeconds: nil))))
        // DKS-545: a folder whose size is not known yet.
        presentation.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "设计稿", transferredBytes: 0, totalBytes: 0,
            remainingSeconds: nil))))
        // Long file names are shortened in the middle on purpose.
        try await Snapshot.take("controller-session-06-file-transfer", knownCutShort: ["正在发送 ", "正在接收 "],
                                window: { sessionWindow(fixture, video: video, $0) })
        presentation.reset()

        try await Snapshot.take("controller-session-07-large-file-confirmation", .window("文件传输")) {
            LargeFileConfirmationView(
                request: LargeFileConfirmation(fileName: "Final Cut 素材.fcpbundle", byteCount: 7_800_000_000,
                                               fileCount: 1, thresholdBytes: 2 * 1024 * 1024 * 1024),
                cancel: {}, send: {})
        }

        // The network dropped: the session reconnects on its own.
        await fixture.peer.report(.failed)
        try await waitUntil { fixture.controller.reconnectStartedAt != nil }
        try await Snapshot.take("controller-session-08-reconnecting", window: { sessionWindow(fixture, video: video, $0) })
        fixture.finish()

        // Someone disconnected the session on the Mac mini.
        let ended = ControllerFixture()
        try await ended.connect(hosts: [host])
        try await ended.startSession(with: host)
        ended.peer.onInput?(.sessionEnded(.peerEnded))
        try await waitUntil { !ended.controller.state.active }
        try await Snapshot.take("controller-session-09-ended", settle: endScreenSettle,
                                window: { sessionWindow(ended, video: video, $0) })
        ended.finish()

        // The host lacks screen recording and accessibility.
        let refused = ControllerFixture()
        try await refused.connect(hosts: [host])
        try #require(await refused.controller.requestSession(with: host))
        await refused.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostPermissionsMissing)))
        try await waitUntil { refused.controller.hostPermissionError != nil }
        try await Snapshot.take("controller-session-10-host-permissions", settle: endScreenSettle,
                                window: { sessionWindow(refused, video: video, $0) })
        refused.finish()

        // DKS-543: the host ended the session to install an update; 「重新连接」 waits until it is back.
        let updating = ControllerFixture()
        try await updating.connect(hosts: [host])
        try await updating.startSession(with: host)
        await updating.connection.deliver(SignalingMessage(.deviceList([
            .host(host.name, id: host.installationID, status: [.inSession, .updating],
                  inUseBy: DeviceReference(name: "dk 的 MacBook Pro", installationID: "controller-1")),
        ])))
        updating.peer.onInput?(.sessionEnded(.peerEnded))
        try await waitUntil { updating.controller.sessionEndScreen?.reconnect == .unavailable }
        try await Snapshot.take("controller-session-11-ended-for-update", settle: endScreenSettle,
                                window: { sessionWindow(updating, video: video, $0) })
        updating.finish()

        // Ended, then the Go service went away too.
        let lost = ControllerFixture()
        try await lost.connect(hosts: [host])
        try await lost.startSession(with: host)
        lost.peer.onInput?(.sessionEnded(.peerEnded))
        try await waitUntil { !lost.controller.state.active }
        lost.connection.finish()
        try await waitUntil { lost.controller.listedHostsAreStale }
        try await Snapshot.take("controller-session-12-ended-without-go-service", settle: endScreenSettle,
                                window: { sessionWindow(lost, video: video, $0) })
        lost.finish()

        // DKS-601: a restored session ended as the host went offline, before its window opened: the controller is
        // back to `.idle`. Should the window be open, it still offers 「关闭窗口」, and 「重新连接」 once the host is back.
        let restored = ControllerFixture(resumeHostID: host.installationID)
        try await restored.connect(hosts: [host])
        try await waitUntil { restored.controller.state == .connecting }
        await restored.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostDisconnected)))
        await restored.connection.deliver(SignalingMessage(.deviceList([
            Device(role: .host, name: host.name, installationID: host.installationID, online: false),
        ])))
        try await waitUntil { restored.controller.state == .idle && restored.controller.sessionEndScreen != nil }
        // The title shows whole: SwiftUI sets its two full-width punctuation marks narrow, which the cut-short check,
        // measuring with AppKit (about 311 pt for its 303), does not.
        try await Snapshot.take("controller-session-17-restore-left-idle", knownCutShort: ["已断开（Mac mini 已离线"],
                                settle: endScreenSettle, window: { sessionWindow(restored, video: video, $0) })
        restored.finish()

        try await Snapshot.take("controller-session-13-lock-prevention") {
            CapturePreventionHelp(text: HostCaptureInterruption.screenLocked.prevention ?? "")
        }
    }

    private func sessionWindow(_ fixture: ControllerFixture, video: WebRTCVideo, _ appearance: NSAppearance.Name,
                               size: CGSize = CGSize(width: 960, height: 540)) -> SnapshotSessionWindow {
        let window = SnapshotSessionWindow(contentRect: CGRect(origin: .zero, size: size),
                                           controller: fixture.controller, defaults: fixture.defaults)
        // Without a session WebRTC has no track to draw: the window shows black.
        let showsPicture = fixture.controller.state.active || fixture.controller.reconnectStartedAt != nil
        window.installContent(
            SessionWindowContent(controller: fixture.controller, video: video, presentation: window.presentation,
                                 isApplicationActive: { true }, closeWindow: {}) {
                if showsPicture { RemoteDesktopPicture() } else { Color.black }
            } permissions: {
                ControllerPermissionRows(controller: fixture.controller, inSession: true, restartForKeyboardCapture: {})
            }
            .environment(\.controlActiveState, .key)
        )
        return window
    }

    /// Feeds one 2560 × 1440 frame through WebRTC, so the session view has a picture size, as with a real host.
    static func pictureVideo() async throws -> WebRTCVideo {
        let video = WebRTCVideo()
        let factory = RTCPeerConnectionFactory()
        let source = factory.videoSource()
        let track = factory.videoTrack(with: source, trackId: "snapshot")
        video.setTrack(track)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 2560, 1440, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: try #require(buffer)), rotation: ._0,
                                  timeStampNs: 1)
        source.capturer(RTCVideoCapturer(delegate: source), didCapture: frame)
        try await waitUntil { video.frameSize != nil }
        return video
    }

    private static func statistics(seconds: Double) -> PeerStatistics {
        PeerStatistics(
            inboundVideo: .init(id: "video", timestampSeconds: seconds, framesPerSecond: 58,
                                framesDecoded: 58 * seconds, bytesReceived: 1_500_000 * seconds,
                                packetsReceived: 1_300 * seconds, packetsLost: 0, jitterBufferDelay: 0.02 * 58 * seconds,
                                jitterBufferEmittedCount: 58 * seconds, totalDecodeTime: 0.004 * 58 * seconds,
                                decoderImplementation: "VideoToolbox", frameWidth: 2560, frameHeight: 1440),
            selectedCandidatePair: .init(localType: .host, remoteType: .host, roundTripTimeSeconds: 0.004)
        )
    }
}

/// A session window that draws as the front window without being ordered in.
final class SnapshotSessionWindow: SessionWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var isVisible: Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func _hasMainAppearance() -> Bool { true }
    @objc func _hasActiveControls() -> Bool { true }
}

/// Stands in for the Mac mini's screen: a wallpaper, a menu bar and a window.
struct RemoteDesktopPicture: View {
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(red: 0.16, green: 0.32, blue: 0.62), Color(red: 0.55, green: 0.33, blue: 0.68)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(.white.opacity(0.55)).frame(height: width * 0.018)
                RoundedRectangle(cornerRadius: width * 0.008)
                    .fill(Color(white: 0.96))
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color(white: 0.88)).frame(height: width * 0.03)
                    }
                    .frame(width: width * 0.52, height: geometry.size.height * 0.55)
                    .offset(x: width * 0.12, y: geometry.size.height * 0.16)
                    .shadow(radius: 8)
            }
        }
        .accessibilityHidden(true)
    }
}
