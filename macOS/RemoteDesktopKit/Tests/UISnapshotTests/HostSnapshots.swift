import AppKit
import Foundation
@testable import HostCore
import Network
@testable import RemoteCore
import SwiftUI
import Testing

// DKS-516: every screen of the host, light and dark, rendered off screen with fake data.

/// A Go service address the user typed on the sign-in step.
private let customAddress = "https://go.example.com:9443"

@Suite(.serialized, .snapshotSuite) @MainActor struct HostSnapshots {
    // MARK: Setup window

    @Test func setupWindow() async throws {
        let signIn = await HostFixture(.init(signedIn: false))
        try await signIn.launch()
        try await Snapshot.take("host-setup-1-sign-in", .window("设置主机")) { setup(signIn) }

        let signingIn = await HostFixture(.init(signedIn: false, answer: .waits))
        try await signingIn.launch()
        Task { await signingIn.account.signIn(email: snapshotEmail, password: "password") }
        try await waitUntil { signingIn.account.isWorking }
        try await Snapshot.take("host-setup-2-signing-in", .window("设置主机")) { setup(signingIn) }

        // Signed out from the menu, then a wrong password.
        let wrongPassword = await HostFixture(.init(answer: .fails(.invalidCredentials)))
        try await wrongPassword.launch()
        await wrongPassword.signaling.signOut(engine: wrongPassword.engine)
        await wrongPassword.account.signIn(email: snapshotEmail, password: "wrong")
        try await Snapshot.take("host-setup-3-sign-in-error", .window("设置主机")) { setup(wrongPassword) }

        let connecting = await HostFixture(.init(signedIn: false, answersPing: false))
        try await connecting.launch()
        await connecting.account.signIn(email: snapshotEmail, password: "password")
        try await waitUntil { connecting.onboarding.step == .connecting }
        try await Snapshot.take("host-setup-4-connecting", .window("设置主机")) { setup(connecting) }

        let unreachable = await HostFixture(.init(signedIn: false, connectionFailure: NWError.posix(.ETIMEDOUT),
                                                  answersPing: false))
        try await unreachable.launch()
        await unreachable.account.signIn(email: snapshotEmail, password: "password")
        try await waitUntil { unreachable.onboarding.connectionProblem != nil }
        try await Snapshot.take("host-setup-5-cannot-connect", .window("设置主机")) { setup(unreachable) }

        let toDo = await HostFixture(.init(screenRecording: false, accessibility: false, notifications: .notDetermined,
                                           loginItem: .notRegistered,
                                           autoLoginUser: nil, screenLock: "screenLock delay is immediate"))
        try await toDo.launch()
        try await toDo.deliver(SignalingMessage(.shareCodeState(codeID: nil)))
        try await waitUntil { toDo.signaling.shareCode.available }
        try await Snapshot.take("host-setup-6-to-do", .window("设置主机")) { setup(toDo) }

        let done = await HostFixture(.init(shareCode: "K7QX-M2PA-9TRD"))
        try await done.launch()
        try await done.deliver(SignalingMessage(.shareCodeState(codeID: "code-1")))
        try await waitUntil { done.signaling.shareCode.available && done.signaling.connectionState == .connected }
        try await Snapshot.take("host-setup-7-done", .window("设置主机")) { setup(done) }

        let legacy = await HostFixture(.init(loginItem: .notRegistered, loginItemFails: true, autoLoginUser: "guest",
                                             screenLock: "screenLock delay is 300 seconds", legacyApp: true))
        try await legacy.launch()
        try await Snapshot.take("host-setup-8-old-host-and-login-item", .window("设置主机")) { setup(legacy) }

        // Installed where this user cannot replace it: updates never install (DKS-504).
        let readOnly = await HostFixture(.init(appReplaceable: false))
        try await readOnly.launch()
        try await Snapshot.take("host-setup-9-cannot-update", .window("设置主机")) { setup(readOnly) }

        // The Go service address (DKS-542): a typed address while collapsed, and the third field once opened.
        try await Snapshot.take("host-setup-10-custom-address", .window("设置主机")) {
            setup(signIn, serverAddress: customAddress)
        }
        try await Snapshot.take("host-setup-11-server-address-field", .window("设置主机")) {
            setup(signIn, serverAddress: customAddress, editsServerAddress: true)
        }

        for fixture in [signIn, signingIn, wrongPassword, connecting, unreachable, toDo, done, legacy, readOnly] {
            await fixture.finish()
        }
    }

    /// DKS-577: the Go service closed the connection itself (1011), so the window does not say to check the network.
    @Test func setupWindowWhenTheGoServiceFails() async throws {
        let failed = await HostFixture(.init(
            signedIn: false,
            connectionFailure: SignalingCloseError(reason: "could not save device registration",
                                                   code: .protocolCode(.internalServerError)),
            answersPing: false
        ))
        try await failed.launch()
        await failed.account.signIn(email: snapshotEmail, password: "password")
        try await waitUntil { failed.onboarding.connectionProblem != nil }
        try await Snapshot.take("host-setup-10-go-service-error", .window("设置主机")) { setup(failed) }
        await failed.finish()
    }

    /// The sign-in step (DKS-542): bordered fields with placeholders, the focus in the email field, and the Go
    /// service address behind a button until it is clicked, with a typed address shown above the button.
    @Test func signInStepFieldsAndServerAddress() async throws {
        let host = await HostFixture(.init(signedIn: false))
        try await host.launch()
        let collapsed = try await Snapshot.contents { setup(host, serverAddress: "") }
        #expect(collapsed.fields == [
            .init(label: "邮箱", placeholder: "name@example.com", value: ""),
            .init(label: "密码", placeholder: "必填", value: ""),
        ])
        #expect(collapsed.focusedPlaceholder == "name@example.com")
        #expect(collapsed.buttons.contains("修改 Go 服务地址…"))
        #expect(!collapsed.texts.contains { $0.value.hasPrefix("Go 服务：") })

        let custom = try await Snapshot.contents { setup(host, serverAddress: customAddress) }
        #expect(custom.fields.map(\.label) == ["邮箱", "密码"])
        #expect(custom.contains("Go 服务：\(customAddress)"))

        // Opened: one form of three fields, where the two were before; the button and the note make way for the
        // field, which has the focus.
        let opened = try await Snapshot.contents {
            setup(host, serverAddress: customAddress, editsServerAddress: true)
        }
        #expect(opened.fields.map(\.label) == ["邮箱", "密码", "Go 服务地址"])
        #expect(opened.fields.last?.value == customAddress)
        #expect(opened.focusedValue == customAddress)
        #expect(Set(opened.fields.map(\.frame.minX)) == Set(collapsed.fields.map(\.frame.minX)))
        #expect(Set(opened.fields.map(\.frame.width)) == Set(collapsed.fields.map(\.frame.width)))
        #expect(!opened.buttons.contains("修改 Go 服务地址…"))
        #expect(!opened.texts.contains { $0.value.hasPrefix("Go 服务：") })

        let wrongPassword = await HostFixture(.init(signedIn: false, answer: .fails(.invalidCredentials)))
        try await wrongPassword.launch()
        await wrongPassword.account.signIn(email: snapshotEmail, password: "wrong")
        let failed = try await Snapshot.contents { setup(wrongPassword, serverAddress: "") }
        // Above the fields. Accessibility frames count y upwards.
        let reason = try #require(failed.text("邮箱或密码不对。没有账号请联系管理员开通。"))
        let email = try #require(failed.fields.first)
        #expect(reason.frame.minY >= email.frame.maxY)

        await host.finish()
        await wrongPassword.finish()
    }

    /// The setup window as `HostStartup.showSetup()` builds it. `serverAddress` stands in for the saved address;
    /// `editsServerAddress` opens the address field. Without it, `HostSetup` keeps its own initial value, so the
    /// checks see the default the app starts with.
    private func setup(_ host: HostFixture, serverAddress: String = "", editsServerAddress: Bool? = nil) -> some View {
        HostWindowLayout.permissionGuide(VStack(alignment: .leading, spacing: 18) {
            HostUpdateLocationNotice(updates: host.updates)
            if let editsServerAddress {
                HostSetup(onboarding: host.onboarding, engine: host.engine, account: host.account,
                          signaling: host.signaling, loginItem: host.loginItem, autoLogin: host.autoLogin,
                          screenLockSetting: host.screenLock, legacyApp: host.legacyApp,
                          changeServerAddress: { _ in }, signInAgain: {}, signOut: {},
                          serverAddress: serverAddress, editsServerAddress: editsServerAddress)
            } else {
                HostSetup(onboarding: host.onboarding, engine: host.engine, account: host.account,
                          signaling: host.signaling, loginItem: host.loginItem, autoLogin: host.autoLogin,
                          screenLockSetting: host.screenLock, legacyApp: host.legacyApp,
                          changeServerAddress: { _ in }, signInAgain: {}, signOut: {}, serverAddress: serverAddress)
            }
        })
    }

    // MARK: Menu bar

    @Test func menuBarPanel() async throws {
        let signedOut = await HostFixture(.init(signedIn: false))
        try await signedOut.launch()
        try await Snapshot.take("host-menu-1-signed-out") { menu(signedOut) }

        let idle = await HostFixture()
        try await idle.launch()
        try await waitUntil { idle.signaling.connectionState == .connected }
        try await Snapshot.take("host-menu-2-idle") { menu(idle) }

        let session = FakeMenuSession(engine: idle.engine, goService: .connected, state: .direct,
                                      controller: "dk 的 MacBook Pro", elapsed: .seconds(25 * 60),
                                      roundTripMilliseconds: 12)
        // The review reports the session row cut short (DKS-516 G2).
        let sessionRow = ["当前会话"]
        try await Snapshot.take("host-menu-3-in-session", knownCutShort: sessionRow) { menu(idle, session: session) }

        let transfers = idle.engine.transferPresentation
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: true, fileName: "季度报告-最终版（修订 3）.key", transferredBytes: 612_000_000,
            totalBytes: 1_480_000_000, remainingSeconds: 95))))
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "设计稿.sketch", transferredBytes: 0, totalBytes: 0,
            remainingSeconds: nil))))
        try await Snapshot.take("host-menu-4-file-transfer", knownCutShort: sessionRow) { menu(idle, session: session) }
        transfers.reset()

        let problem = FakeMenuSession(engine: idle.engine, goService: .connected,
                                      state: .inputChannelClosed(installationID: "controller-1"),
                                      controller: "dk 的 MacBook Pro")
        try await Snapshot.take("host-menu-5-session-problem") { menu(idle, session: problem) }

        let unreachable = await HostFixture(.init(screenRecording: false,
                                                  connectionFailure: NWError.posix(.ETIMEDOUT)))
        try await unreachable.launch()
        try await waitUntil {
            if case .reconnecting = unreachable.signaling.connectionState { true } else { false }
        }
        try await Snapshot.take("host-menu-6-cannot-connect") { menu(unreachable) }

        MenuBarIcons.loadTemplate()
        try await Snapshot.take("host-menu-7-menu-bar-icons") { MenuBarIcons() }

        // Updates (DKS-504): downloading, downloaded and waiting with 「立即安装」, failed, and installed where this
        // user cannot replace the app.
        idle.updates.downloading(version: "0.4.0（57）")
        try await Snapshot.take("host-menu-8-update-downloading") { menu(idle) }
        idle.updates.readyToInstall(version: "0.4.0（57）", install: {})
        try await Snapshot.take("host-menu-9-update-ready", knownCutShort: sessionRow) { menu(idle, session: session) }
        idle.updates.failed("下载的更新签名不对")
        try await Snapshot.take("host-menu-10-update-failed") { menu(idle) }
        let readOnly = await HostFixture(.init(appReplaceable: false))
        try await readOnly.launch()
        try await Snapshot.take("host-menu-11-cannot-update") { menu(readOnly) }

        for fixture in [signedOut, idle, unreachable, readOnly] { await fixture.finish() }
    }

    private func menu(_ host: HostFixture, session: (any HostMenuSession)? = nil) -> some View {
        HostWindowLayout.menuPanel(
            HostMenuContent(
                engine: host.engine, session: session ?? host.engine, onboarding: host.onboarding,
                account: host.account, updates: host.updates, goService: host.signaling.connectionState,
                actions: HostMenuActions(retryGoService: {}, showSetup: {}, showSessionRecovery: { _, _, _ in },
                                         disconnect: { _ in }, signOut: {}, exportDiagnostics: {}, showSettings: {})
            )
        )
        .background(.regularMaterial)
    }

    // MARK: Settings window and prompts

    @Test func settingsWindow() async throws {
        let shared = await HostFixture(.init(shareCode: "K7QX-M2PA-9TRD"))
        try await shared.launch()
        try await shared.deliver(SignalingMessage(.shareCodeState(codeID: "code-1")))
        try await waitUntil { shared.signaling.shareCode.available }
        try await Snapshot.take("host-settings-1-share-code", .window("主机设置")) {
            HostSettings(loginItem: shared.loginItem, account: shared.account, signaling: shared.signaling,
                         engine: shared.engine)
        }

        let offline = await HostFixture(.init(loginItem: .requiresApproval, connects: false))
        try await offline.launch()
        try await Snapshot.take("host-settings-2-approval-and-offline", .window("主机设置")) {
            HostSettings(loginItem: offline.loginItem, account: offline.account, signaling: offline.signaling,
                         engine: offline.engine)
        }

        // Thumbnails for share code users switched on (DKS-515).
        let thumbnails = await HostFixture(.init(thumbnailsToShareCodeUsers: true))
        try await thumbnails.launch()
        try await thumbnails.deliver(SignalingMessage(.shareCodeState(codeID: nil)))
        try await waitUntil { thumbnails.signaling.shareCode.available }
        try await Snapshot.take("host-settings-3-thumbnails-for-share-codes", .window("主机设置")) {
            HostSettings(loginItem: thumbnails.loginItem, account: thumbnails.account, signaling: thumbnails.signaling,
                         engine: thumbnails.engine)
        }
        await shared.finish()
        await offline.finish()
        await thumbnails.finish()
    }
}

/// The four menu bar icons, on a light and a dark menu bar: the template comes from the host's asset catalog.
private struct MenuBarIcons: View {
    var body: some View {
        HStack(spacing: 18) {
            ForEach([HostMenuIcon.idle, .connecting, .active, .error], id: \.self) { icon in
                VStack(spacing: 6) {
                    icon.label
                        .frame(width: 22, height: 22)
                    Text(Self.title(icon)).font(.caption)
                }
            }
        }
        .padding(14)
    }

    private static func title(_ icon: HostMenuIcon) -> String {
        switch icon {
        case .idle: "空闲"
        case .connecting: "正在连接"
        case .active: "会话中"
        case .error: "出错"
        }
    }

    /// `HostMenuIcon.label` asks for `NSImage(named: "MenuBarIcon")`; the test bundle has no asset catalog.
    static func loadTemplate() {
        guard NSImage(named: "MenuBarIcon") == nil else { return }
        var assets = URL(filePath: #filePath)
        for _ in 0..<4 { assets.deleteLastPathComponent() }
        assets.append(path: "Host/Assets.xcassets/MenuBarIcon.imageset")
        let image = NSImage(size: NSSize(width: 18, height: 18))
        for file in ["MenuBarIcon-18.png", "MenuBarIcon-36.png"] {
            if let rep = NSImageRep(contentsOf: assets.appending(path: file)) {
                rep.size = NSSize(width: 18, height: 18)
                image.addRepresentation(rep)
            }
        }
        image.isTemplate = true
        image.setName("MenuBarIcon")
    }
}

// MARK: - Prompts

/// The alerts both apps show with `NSAlert`. Their text is copied from the code that shows them, which runs them
/// modally and cannot render off screen.
@Suite(.serialized, .snapshotSuite) @MainActor struct AlertSnapshots {
    @Test func hostAlerts() async throws {
        let recovery = HostSessionState.inputChannelClosed(installationID: "controller-1")
            .menuRow(controller: "dk 的 MacBook Pro", elapsed: .seconds(60))
        guard case let .showSessionRecovery(guidance, _) = try #require(recovery.action) else {
            Issue.record("the closed input channel lost its recovery hint")
            return
        }
        try await Snapshot.takeAlert("host-prompt-1-session-recovery", app: "Host",
                                     message: recovery.detail, information: guidance,
                                     buttons: ["取消", "断开会话"])
        try await Snapshot.takeAlert("host-prompt-2-sign-out", app: "Host",
                                     message: "退出登录？",
                                     information: "会结束当前会话。" + HostSetup.signOutNote, buttons: ["退出登录", "取消"])
        try await Snapshot.takeAlert("host-prompt-3-replace-share-code", app: "Host",
                                     message: "换一个分享码？",
                                     information: "旧的分享码会立即失效，正在用它连接的控制端会马上断开。",
                                     buttons: ["换一个", "取消"])
        try await Snapshot.takeAlert("host-prompt-4-install-update-now", app: "Host",
                                     message: "现在安装更新？",
                                     information: "会结束当前会话。主机装好后自动重新打开，几十秒后重新上线。",
                                     buttons: ["结束会话并安装", "取消"])
        // The menu's 「当前会话」 row after a session that could not connect directly or through TURN (DKS-577).
        for (number, reason, slug) in [(5, DisconnectReason.relayNotConfigured, "relay-not-configured"),
                                       (6, .relayUnreachable, "relay-unreachable")] {
            let row = HostSessionState.disconnected(reason).menuRow(controller: "dk 的 MacBook Pro", elapsed: .zero)
            guard case let .showSessionRecovery(guidance, _) = try #require(row.action) else {
                Issue.record("\(reason) lost its recovery hint")
                return
            }
            try await Snapshot.takeAlert("host-prompt-\(number)-\(slug)", app: "Host",
                                         message: row.detail, information: guidance, buttons: ["好"])
        }
    }

    @Test func controllerAlerts() async throws {
        try await Snapshot.takeAlert("controller-prompt-1-sign-out", app: "Controller",
                                     message: "退出登录？",
                                     information: "会结束当前会话。" + ControllerAccountText.signOutNote,
                                     buttons: ["退出登录", "取消"])
        try await Snapshot.takeAlert("controller-prompt-2-remove-shared-host", app: "Controller",
                                     message: "移除「老张的 Mac mini」？",
                                     information: "会结束和它的会话，并删掉存着的分享码。之后要再输入分享码才能使用。",
                                     buttons: ["移除", "取消"])
    }
}
