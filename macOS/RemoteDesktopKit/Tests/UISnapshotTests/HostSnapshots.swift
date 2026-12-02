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

        // DKS-547: one step left, folded steps above it and its button prominent; ready with a recommended step
        // left; and every step done while the host is offline.
        let oneLeft = await HostFixture(.init(loginItem: .requiresApproval))
        try await oneLeft.launch()
        try await Snapshot.take("host-setup-12-one-step-left", .window("设置主机")) { setup(oneLeft) }
        let recommended = await HostFixture(.init(screenLock: "screenLock delay is immediate"))
        try await recommended.launch()
        try await waitUntil { recommended.signaling.connectionState == .connected }
        try await Snapshot.take("host-setup-13-ready-step-recommended", .window("设置主机")) { setup(recommended) }
        let offline = await HostFixture(.init(connects: false))
        try await offline.launch()
        try await Snapshot.take("host-setup-14-done-offline", .window("设置主机")) { setup(offline) }

        // DKS-543: the Go service refuses this version, so the update comes first.
        let outdated = try await outdatedHost()
        try await Snapshot.take("host-setup-15-needs-update", .window("设置主机")) { setup(outdated) }
        // Set up before, and refused after an upgrade of the Go service.
        let outdatedLater = try await outdatedHost(signedInBefore: true)
        try await Snapshot.take("host-setup-16-needs-update-after-setup", .window("设置主机")) { setup(outdatedLater) }

        for fixture in [signIn, signingIn, wrongPassword, connecting, unreachable, toDo, done, legacy, readOnly,
                        oneLeft, recommended, offline, outdated, outdatedLater] {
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

    /// DKS-547: the line at the top counts the steps left, finished steps fold into one line, the old Host.app is a
    /// banner rather than a step, and step 3's switch no longer repeats the step's title.
    @Test func setupWindowProgress() async throws {
        let toDo = await HostFixture(.init(screenRecording: false, accessibility: false, notifications: .notDetermined,
                                           loginItem: .notRegistered,
                                           autoLoginUser: nil, screenLock: "screenLock delay is immediate"))
        try await toDo.launch()
        let open = try await Snapshot.contents { setup(toDo) }
        #expect(open.contains("还差 4 步"))
        #expect(open.checkBoxes == ["登录 Mac 时自动打开主机"])
        #expect(open.contains("屏幕录制、未开启"))
        // Step 1 folded: the account and 「退出登录」 on one line, without the step's note.
        let signedIn = try #require(open.text(snapshotEmail))
        let signOut = try #require(open.button(HostSignOut.buttonTitle))
        #expect(abs(signedIn.frame.midY - signOut.frame.midY) < 4)
        #expect(!open.contains(HostSignOut.note))

        let done = await HostFixture(.init(shareCode: "K7QX-M2PA-9TRD"))
        try await done.launch()
        try await done.deliver(SignalingMessage(.shareCodeState(codeID: "code-1")))
        try await waitUntil { done.signaling.connectionState == .connected }
        let ready = try await Snapshot.contents { setup(done) }
        #expect(ready.contains("主机已就绪"))
        #expect(ready.contains("控制端登录同一账号即可连接。"))
        // Every step folded; the optional share code stays open.
        #expect(!ready.texts.contains { $0.value.hasPrefix("屏幕录制") })
        #expect(ready.checkBoxes.isEmpty)
        #expect(!ready.buttons.contains("打开锁屏设置"))
        #expect(ready.buttons.contains("复制"))

        let legacy = await HostFixture(.init(loginItem: .notRegistered, loginItemFails: true, autoLoginUser: "guest",
                                             screenLock: "screenLock delay is 300 seconds", legacyApp: true))
        try await legacy.launch()
        let banner = try await Snapshot.contents { setup(legacy) }
        #expect(banner.contains("还差 3 步"))
        #expect(banner.contains("还装着旧版主机"))
        #expect(!banner.contains("删除旧版主机"))
        // Below the line at the top, above the steps. Accessibility frames count y upwards.
        let headline = try #require(banner.text("还差 3 步"))
        let bannerTitle = try #require(banner.text("还装着旧版主机"))
        let firstStep = try #require(banner.text(snapshotEmail))
        #expect(headline.frame.minY > bannerTitle.frame.maxY)
        #expect(bannerTitle.frame.minY > firstStep.frame.maxY)

        // The required permissions granted but notifications off: step 2 is done, yet stays open with the button
        // the menu's 「权限」 row leads to.
        let noNotifications = await HostFixture(.init(notifications: .denied))
        try await noNotifications.launch()
        try await waitUntil { noNotifications.engine.notificationPermissionStatus == .disabled }
        let optional = try await Snapshot.contents { setup(noNotifications) }
        #expect(optional.contains("主机已就绪"))
        #expect(optional.contains("通知（可选）、未开启"))
        #expect(optional.buttons.contains("设置通知权限"))

        await toDo.finish()
        await done.finish()
        await legacy.finish()
        await noNotifications.finish()
    }

    /// DKS-548 I3: the steps scroll, so the window can be shorter than they are. At its minimum height and at the
    /// height it opens at most, nothing is cut short.
    @Test func setupWindowScrolls() async throws {
        let toDo = await HostFixture(.init(screenRecording: false, accessibility: false, notifications: .notDetermined,
                                           loginItem: .notRegistered, loginItemFails: true, autoLoginUser: nil,
                                           screenLock: "screenLock delay is immediate", legacyApp: true))
        try await toDo.launch()
        try await toDo.deliver(SignalingMessage(.shareCodeState(codeID: nil)))
        try await waitUntil { toDo.signaling.shareCode.available }
        let full = try await Snapshot.contents { setup(toDo) }
        let lastText = try #require(full.texts.last)
        let steps = try #require(full.texts.first).frame.maxY - lastText.frame.minY
        #expect(steps > HostWindowLayout.setupMaxFittedHeight, "这个状态的步骤要比最大初始高度高，才看得出滚动")

        for (name, height) in [("host-setup-17-minimum-height", HostWindowLayout.setupMinHeight),
                               ("host-setup-18-tallest-initial", HostWindowLayout.setupMaxFittedHeight)] {
            try await Snapshot.take(name, .window("设置主机", resizable: true),
                                    size: CGSize(width: HostWindowLayout.setupWidth, height: height)) { setup(toDo) }
        }
        await toDo.finish()
    }

    /// DKS-592: while 「换一个…」 or 「生成分享码」 waits for the new code, the progress sits next to the buttons, so the
    /// steps keep their height and the setup window, which follows them, does not grow and shrink back.
    @Test func makingAShareCodeKeepsTheStepsHeight() async throws {
        let replace = await HostFixture(.init(shareCode: "K7QX-M2PA-9TRD"))
        try await replace.launch()
        try await replace.deliver(SignalingMessage(.shareCodeState(codeID: "code-1")))
        let make = await HostFixture()
        try await make.launch()
        try await make.deliver(SignalingMessage(.shareCodeState(codeID: nil)))
        for (name, host) in [("换一个", replace), ("生成分享码", make)] {
            try await waitUntil { host.signaling.shareCode.available && host.signaling.connectionState == .connected }
            let before = rowsHeight(host)
            host.signaling.createShareCode()
            #expect(host.signaling.shareCode.isCreating, "\(name)")
            #expect(rowsHeight(host) == before, "\(name)：等新分享码时分享码这一步的高度变了")
        }
        try await Snapshot.take("host-setup-19-replacing-share-code", .window("设置主机")) { setup(replace) }
        await replace.finish()
        await make.finish()
    }

    /// The share code rows' height, laid out at the steps' width.
    private func rowsHeight(_ host: HostFixture) -> CGFloat {
        NSHostingView(rootView: HostShareCodeRows(account: host.account, signaling: host.signaling).frame(width: 380))
            .fittingSize.height
    }

    /// DKS-585 review, DKS-548 I3: the menu's account row brings step 1 into view, from a window scrolled down and
    /// from one whose banners push step 1 below its bottom edge.
    @Test func theAccountRowScrollsToStepOne() async throws {
        // Three banners above step 1: the app cannot update itself, an old Host.app, and the Go service wants a newer
        // host.
        let host = await HostFixture(.init(legacyApp: true,
                                           connectionFailure: SignalingExit.upgradeRequired(minimumAppVersion: "0.4"),
                                           answersPing: false, appReplaceable: false))
        try await host.launch()
        try await waitUntil { host.onboarding.needsAppUpdate }
        let scroll = HostSetupScroll()
        try await Snapshot.oneAtATime {
            Accessibility.enable()
            let hosting = NSHostingView(rootView: setup(host, scroll: scroll)
                .environment(\.locale, Locale(identifier: "zh-Hans")))
            let window = SnapshotWindow(
                contentRect: CGRect(x: 0, y: 0, width: HostWindowLayout.setupWidth, height: HostWindowLayout.setupMinHeight),
                styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            defer { window.contentView = nil }
            let visible = window.contentRect(forFrameRect: window.frame)
            @MainActor func stepOneShows() async throws -> Bool {
                for _ in 0..<40 {
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                }
                let account = try #require(Accessibility.staticTexts(in: hosting).first { $0.value == snapshotEmail })
                return account.frame.minY >= visible.minY && account.frame.maxY <= visible.maxY
            }

            let belowBanners = try await stepOneShows()
            #expect(!belowBanners, "三条横幅下面，第 1 步应该在窗口底边以下")
            scroll.showAccount()
            let afterFirstRequest = try await stepOneShows()
            #expect(afterFirstRequest)

            // Scrolled to the bottom, as after reading the share code.
            @MainActor func scrollToTheBottom() throws {
                let scrollView = try #require(Self.scrollView(in: hosting))
                let document = try #require(scrollView.documentView)
                scrollView.contentView.scroll(
                    to: NSPoint(x: 0, y: document.frame.height - scrollView.contentView.bounds.height))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            try scrollToTheBottom()
            let scrolledDown = try await stepOneShows()
            #expect(!scrolledDown)
            scroll.showAccount()
            let afterSecondRequest = try await stepOneShows()
            #expect(afterSecondRequest)

            // Opened again some other way, such as 「打开主机窗口…」: where the user left it, not step 1 again.
            try scrollToTheBottom()
            window.contentView = nil
            window.contentView = hosting
            let reopened = try await stepOneShows()
            #expect(!reopened, "没有新的请求，重新出现时不该再滚到第 1 步")
        }
        await host.finish()
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    /// Signed in on a Go service that wants a newer host: right after signing in, or with a credential from before.
    private func outdatedHost(signedInBefore: Bool = false) async throws -> HostFixture {
        let host = await HostFixture(.init(signedIn: signedInBefore,
                                           connectionFailure: SignalingExit.upgradeRequired(minimumAppVersion: "0.4"),
                                           answersPing: false))
        try await host.launch()
        if !signedInBefore { await host.account.signIn(email: snapshotEmail, password: "password") }
        try await waitUntil { host.onboarding.needsAppUpdate }
        return host
    }

    /// 「需要更新主机」 with 「检查更新…」 as the default button and 「重试」 next to it (DKS-543), in the connecting step
    /// and for a host set up before.
    @Test(arguments: [false, true]) func outdatedHostOffersTheUpdateFirst(signedInBefore: Bool) async throws {
        let outdated = try await outdatedHost(signedInBefore: signedInBefore)
        let contents = try await Snapshot.contents { setup(outdated) }
        #expect(contents.contains("需要更新主机"))
        #expect(contents.contains("主机版本过低，请升级到 0.4 或更高版本。"))
        let buttons = contents.buttons.filter { ["重试", "检查更新…"].contains($0) }
        #expect(buttons == ["重试", "检查更新…"])
        #expect(outdated.onboarding.needsAttention)
        await outdated.finish()

        let unreachable = await HostFixture(.init(signedIn: false, connectionFailure: NWError.posix(.ETIMEDOUT),
                                                  answersPing: false))
        try await unreachable.launch()
        await unreachable.account.signIn(email: snapshotEmail, password: "password")
        try await waitUntil { unreachable.onboarding.connectionProblem != nil }
        let failed = try await Snapshot.contents { setup(unreachable) }
        #expect(!failed.contains("需要更新主机"))
        #expect(!failed.buttons.contains("检查更新…"))
        await unreachable.finish()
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
    private func setup(
        _ host: HostFixture, serverAddress: String = "", editsServerAddress: Bool? = nil,
        signOut: @escaping () -> Void = {}, scroll: HostSetupScroll? = nil
    ) -> some View {
        HostWindowLayout.setupView(Group {
            if let editsServerAddress {
                HostSetup(onboarding: host.onboarding, engine: host.engine, account: host.account,
                          signaling: host.signaling, loginItem: host.loginItem, autoLogin: host.autoLogin,
                          screenLockSetting: host.screenLock, legacyApp: host.legacyApp, updates: host.updates,
                          changeServerAddress: { _ in }, signInAgain: {}, signOut: signOut,
                          serverAddress: serverAddress, editsServerAddress: editsServerAddress)
            } else {
                HostSetup(onboarding: host.onboarding, engine: host.engine, account: host.account,
                          signaling: host.signaling, loginItem: host.loginItem, autoLogin: host.autoLogin,
                          screenLockSetting: host.screenLock, legacyApp: host.legacyApp, updates: host.updates,
                          changeServerAddress: { _ in }, signInAgain: {}, signOut: signOut, serverAddress: serverAddress)
            }
        }, scroll: scroll)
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
        // The controller's name has a line of its own: the row is no longer cut short (DKS-547 G2).
        try await Snapshot.take("host-menu-3-in-session") { menu(idle, session: session) }

        let transfers = idle.engine.transferPresentation
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: true, fileName: "季度报告-最终版（修订 3）.key", transferredBytes: 612_000_000,
            totalBytes: 1_480_000_000, remainingSeconds: 95))))
        transfers.receive(.file(.progress(FileTransferProgress(
            id: UUID(), receiving: false, fileName: "设计稿.sketch", transferredBytes: 0, totalBytes: 0,
            remainingSeconds: nil))))
        try await Snapshot.take("host-menu-4-file-transfer") { menu(idle, session: session) }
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

        MenuBarTemplate.load()
        try await Snapshot.take("host-menu-7-menu-bar-icons") { MenuBarIcons() }

        // Updates (DKS-504): downloading, downloaded and waiting with 「立即安装」, failed, and installed where this
        // user cannot replace the app.
        idle.updates.downloading(version: "0.4.0（57）")
        try await Snapshot.take("host-menu-8-update-downloading") { menu(idle) }
        idle.updates.readyToInstall(version: "0.4.0（57）", install: {})
        try await Snapshot.take("host-menu-9-update-ready") { menu(idle, session: session) }
        idle.updates.failed("下载的更新签名不对")
        try await Snapshot.take("host-menu-10-update-failed") { menu(idle) }
        let readOnly = await HostFixture(.init(appReplaceable: false))
        try await readOnly.launch()
        try await Snapshot.take("host-menu-11-cannot-update") { menu(readOnly) }

        // The row under the pointer, as `HostMenuRowStyle` draws it while hovering (DKS-547 G1).
        try await Snapshot.take("host-menu-12-highlighted-rows") { HighlightedMenuRows() }

        // DKS-543: refused for its version after it was set up. The Go service row in the host group says so and
        // opens the host window, which the red dot marks.
        let outdated = try await outdatedHost(signedInBefore: true)
        try await Snapshot.take("host-menu-13-needs-update") { menu(outdated) }
        let contents = try await Snapshot.contents { menu(outdated) }
        // In the host group: after the session's rows, right above 「权限」 and 「打开主机窗口…」.
        let row = try #require(contents.buttons.firstIndex { $0.contains("需要更新主机 · 请升级到 0.4 或更高版本") })
        let window = try #require(contents.buttons.firstIndex(of: "打开主机窗口…"))
        #expect(contents.buttons[row].hasPrefix("Go 服务"))
        #expect(row < window)
        #expect(outdated.onboarding.needsAttention)

        for fixture in [signedOut, idle, unreachable, readOnly, outdated] { await fixture.finish() }
    }

    /// DKS-547: the session, the host and the app in that order; no 「退出登录」; the permissions listed only with
    /// a problem; and the controller's name on a line of its own.
    @Test func menuBarPanelGroups() async throws {
        let idle = await HostFixture()
        try await idle.launch()
        try await waitUntil { idle.signaling.connectionState == .connected }
        let session = FakeMenuSession(engine: idle.engine, goService: .connected, state: .direct,
                                      controller: "dk 的 MacBook Pro", elapsed: .seconds(25 * 60),
                                      roundTripMilliseconds: 12)
        let inSession = try await Snapshot.contents { menu(idle, session: session) }
        // The account is a row of its own that opens the setup window (DKS-585), still without signing out here.
        // 「卸载」 right above 「退出」 (DKS-594).
        let items = ["断开会话", "账号：\(snapshotEmail)", "打开主机窗口…", "设置…", "导出诊断信息…", "关于 MacDesktop Host",
                     "卸载 MacDesktop Host…", "退出 MacDesktop Host"]
        #expect(inSession.buttons.filter(items.contains) == items)
        #expect(!inSession.buttons.contains { $0.hasPrefix("退出登录") })
        // Top to bottom; accessibility frames count y upwards.
        let tops = items.compactMap { inSession.button($0)?.frame.maxY }
        #expect(tops == tops.sorted(by: >))
        // Every item starts at the same left edge and spans the panel's width.
        #expect(Set(items.compactMap { inSession.button($0)?.frame.minX }).count == 1)
        #expect(Set(items.compactMap { inSession.button($0)?.frame.width }).count == 1)

        // A combined row joins its texts with 「、」.
        let sessionRow = try #require(inSession.text("当前会话、dk 的 MacBook Pro、直连 · 12 ms · 已连接 25 分钟"))
        let goServiceRow = try #require(inSession.text("Go 服务、已连接"))
        #expect(sessionRow.frame.height > goServiceRow.frame.height * 1.7)
        #expect(sessionRow.frame.maxY > goServiceRow.frame.maxY)
        // All permissions granted: the 「权限」 row alone.
        #expect(inSession.buttons.contains { $0.hasPrefix("权限") })
        #expect(!inSession.texts.contains { $0.value.hasPrefix("屏幕录制") })

        let missing = await HostFixture(.init(screenRecording: false))
        try await missing.launch()
        let problem = try await Snapshot.contents { menu(missing) }
        #expect(problem.texts.contains { $0.value.hasPrefix("屏幕录制") })
        #expect(problem.buttons.contains("授权屏幕录制"))

        await idle.finish()
        await missing.finish()
    }

    private func menu(
        _ host: HostFixture, session: (any HostMenuSession)? = nil, showSetup: @escaping () -> Void = {},
        showAccount: @escaping () -> Void = {}
    ) -> some View {
        HostWindowLayout.menuPanel(
            HostMenuContent(
                engine: host.engine, session: session ?? host.engine, onboarding: host.onboarding,
                account: host.account, updates: host.updates, goService: host.signaling.connectionState,
                actions: HostMenuActions(retryGoService: {}, showSetup: showSetup, showAccount: showAccount,
                                         showSessionRecovery: { _, _, _ in }, disconnect: { _ in },
                                         exportDiagnostics: {}, showSettings: {}, uninstall: {})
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
            settings(shared)
        }

        let offline = await HostFixture(.init(loginItem: .requiresApproval, connects: false))
        try await offline.launch()
        try await Snapshot.take("host-settings-2-approval-and-offline", .window("主机设置")) {
            settings(offline)
        }

        // Thumbnails for share code users switched on (DKS-515).
        let thumbnails = await HostFixture(.init(thumbnailsToShareCodeUsers: true))
        try await thumbnails.launch()
        try await thumbnails.deliver(SignalingMessage(.shareCodeState(codeID: nil)))
        try await waitUntil { thumbnails.signaling.shareCode.available }
        try await Snapshot.take("host-settings-3-thumbnails-for-share-codes", .window("主机设置")) {
            settings(thumbnails)
        }

        // A grouped form with 「启动」, the thumbnails and 「分享码」 (DKS-546).
        let contents = try await Snapshot.contents(waitsForFocus: false) {
            settings(shared)
        }
        #expect(contents.headings == ["账号", "启动", "缩略图", "分享码"])

        // Signed out, 「账号」 offers to sign in instead (DKS-585).
        let signedOut = await HostFixture(.init(signedIn: false))
        try await signedOut.launch()
        try await Snapshot.take("host-settings-4-signed-out", .window("主机设置")) { settings(signedOut) }

        await shared.finish()
        await offline.finish()
        await thumbnails.finish()
        await signedOut.finish()
    }

    /// DKS-585: 「退出登录…」 in the settings and in step 1 of the setup window call the sign-out they are given; the
    /// menu's account row opens the setup window at step 1 (DKS-548 I3, see `theAccountRowScrollsToStepOne`). That
    /// the app gives both `HostStartup.signOut()` is in `HostApp.swift`, which no test target builds.
    @Test func signOutEntries() async throws {
        let host = await HostFixture()
        try await host.launch()
        try await waitUntil { host.signaling.connectionState == .connected }
        let calls = SignOutEntryCounts()

        let account = try await Snapshot.contents(waitsForFocus: false) { settings(host, calls: calls) }
        #expect(account.contains(snapshotEmail))
        #expect(account.contains(snapshotServer))
        #expect(account.contains(HostSignOut.note))
        // Beside the account. Accessibility frames count y upwards.
        let email = try #require(account.text(snapshotEmail))
        let button = try #require(account.button(HostSignOut.buttonTitle))
        #expect(abs(email.frame.midY - button.frame.midY) < 4)
        #expect(button.frame.minX > email.frame.maxX)
        #expect(calls.signOut == 0)

        _ = try await Snapshot.contents(waitsForFocus: false, pressing: [.button(HostSignOut.buttonTitle)]) {
            settings(host, calls: calls)
        }
        #expect(calls.signOut == 1)
        _ = try await Snapshot.contents(waitsForFocus: false, pressing: [.button(HostSignOut.buttonTitle)]) {
            setup(host, signOut: calls.signOutAction)
        }
        #expect(calls.signOut == 2)
        #expect(calls.showSetup == 0)

        _ = try await Snapshot.contents(waitsForFocus: false, pressing: [.button("账号：\(snapshotEmail)")]) {
            menu(host, showSetup: calls.showSetupAction, showAccount: calls.showAccountAction)
        }
        #expect(calls.showAccount == 1)
        #expect(calls.showSetup == 0)
        #expect(calls.signOut == 2)

        // Signed out: no account row in the menu, and the settings sign in instead.
        let signedOut = await HostFixture(.init(signedIn: false))
        try await signedOut.launch()
        let signedOutMenu = try await Snapshot.contents(waitsForFocus: false) { menu(signedOut) }
        #expect(!signedOutMenu.buttons.contains { $0.hasPrefix("账号") })
        let signIn = try await Snapshot.contents(waitsForFocus: false, pressing: [.button("登录…")]) {
            settings(signedOut, calls: calls)
        }
        #expect(calls.showSetup == 1)
        #expect(signIn.contains("未登录"))
        #expect(!signIn.buttons.contains(HostSignOut.buttonTitle))
        #expect(calls.signOut == 2)

        // Refused for its version after it was set up (DKS-543): the banner stays above step 1, which still has the
        // account and 「退出登录…」. Accessibility frames count y upwards.
        let outdated = try await outdatedHost(signedInBefore: true)
        let refused = try await Snapshot.contents(waitsForFocus: false) { setup(outdated) }
        let banner = try #require(refused.text("需要更新主机"))
        let refusedAccount = try #require(refused.text(snapshotEmail))
        #expect(banner.frame.minY > refusedAccount.frame.maxY)
        #expect(refused.buttons.contains(HostSignOut.buttonTitle))
        // The menu's 「需要更新主机」 row is the Go service row, above the account row.
        let refusedMenu = try await Snapshot.contents(waitsForFocus: false) { menu(outdated) }
        let goService = try #require(refusedMenu.buttons.firstIndex { $0.hasPrefix("Go 服务") })
        let accountRow = try #require(refusedMenu.buttons.firstIndex(of: "账号：\(snapshotEmail)"))
        #expect(goService < accountRow)

        await host.finish()
        await signedOut.finish()
        await outdated.finish()
    }

    /// The menu's account row says where signing out is only when step 1 has 「退出登录…」(DKS-585 review).
    @Test func accountRowHintFollowsTheStep() {
        #expect(HostMenuContent.accountRowHint(.setUp) == "打开「设置主机」窗口，在第 1 步退出登录")
        #expect(HostMenuContent.accountRowHint(.connecting) == "打开「设置主机」窗口")
        #expect(HostMenuContent.accountRowHint(.signIn) == "打开「设置主机」窗口")
    }

    /// The settings window as `HostStartup.showSettings()` builds it.
    private func settings(_ host: HostFixture, calls: SignOutEntryCounts? = nil) -> some View {
        HostSettings(loginItem: host.loginItem, account: host.account, signaling: host.signaling, engine: host.engine,
                     signOut: calls?.signOutAction ?? {}, showSetup: calls?.showSetupAction ?? {})
    }
}

/// How often the entries to signing out were used.
@MainActor private final class SignOutEntryCounts {
    var signOut = 0
    var showSetup = 0
    var showAccount = 0

    var signOutAction: () -> Void { { self.signOut += 1 } }
    var showSetupAction: () -> Void { { self.showSetup += 1 } }
    var showAccountAction: () -> Void { { self.showAccount += 1 } }
}

/// A status row with a problem and an item, each drawn plain and under the pointer: the highlight cannot be hovered
/// off screen.
private struct HighlightedMenuRows: View {
    var body: some View {
        HostWindowLayout.menuPanel(VStack(alignment: .leading, spacing: 0) {
            ForEach([false, true], id: \.self) { highlighted in
                HostMenuStatusLabel(title: "Go 服务", problem: true, showsChevron: true) {
                    Text(verbatim: "正在重连 · 上次：网络连接已中断").foregroundStyle(.secondary)
                }
                .hostMenuRow(highlighted: highlighted)
            }
            HostMenuSeparator()
            ForEach([false, true], id: \.self) { highlighted in
                Text(highlighted ? "设置…" : "打开主机窗口…").hostMenuRow(highlighted: highlighted)
            }
        })
        .background(.regularMaterial)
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
}

// MARK: - Prompts

/// The alerts both apps show with `NSAlert`, as the app builds them (DKS-548 H1): it runs them modally, so they render
/// here from the same factories.
@Suite(.serialized, .snapshotSuite) @MainActor struct AlertSnapshots {
    @Test func hostAlerts() async throws {
        let recovery = HostSessionState.inputChannelClosed(installationID: "controller-1")
            .menuRow(controller: "dk 的 MacBook Pro", elapsed: .seconds(60))
        guard case let .showSessionRecovery(guidance, _) = try #require(recovery.action) else {
            Issue.record("the closed input channel lost its recovery hint")
            return
        }
        try await Snapshot.takeAlert("host-prompt-1-session-recovery", app: "Host") {
            HostSessionRecovery.makeAlert(reason: recovery.detail, guidance: guidance, offersDisconnect: true)
        }
        try await Snapshot.takeAlert("host-prompt-2-sign-out", app: "Host") { HostSignOut.makeAlert() }
        try await Snapshot.takeAlert("host-prompt-3-replace-share-code", app: "Host") {
            HostShareCodeRows.makeReplacementAlert()
        }
        try await Snapshot.takeAlert("host-prompt-4-install-update-now", app: "Host") { HostUpdateRows.makeAlert() }
        // The menu's 「当前会话」 row after a session that could not connect directly or through TURN (DKS-577).
        for (number, reason, slug) in [(5, DisconnectReason.relayNotConfigured, "relay-not-configured"),
                                       (6, .relayUnreachable, "relay-unreachable")] {
            let row = HostSessionState.disconnected(reason).menuRow(controller: "dk 的 MacBook Pro", elapsed: .zero)
            guard case let .showSessionRecovery(guidance, _) = try #require(row.action) else {
                Issue.record("\(reason) lost its recovery hint")
                return
            }
            try await Snapshot.takeAlert("host-prompt-\(number)-\(slug)", app: "Host") {
                HostSessionRecovery.makeAlert(reason: row.detail, guidance: guidance, offersDisconnect: false)
            }
        }
        // 「卸载 MacDesktop Host…」 (DKS-594), also when the Go service cannot be told, and on a host that is not signed
        // in (DKS-600).
        try await Snapshot.takeAlert("host-prompt-7-uninstall", app: "Host") { AppUninstall.makeAlert(role: .host) }
        try await Snapshot.takeAlert("host-prompt-8-uninstall-offline", app: "Host") {
            AppUninstall.makeAlert(role: .host, signOut: .unreachable)
        }
        try await Snapshot.takeAlert("host-prompt-9-uninstall-not-signed-in", app: "Host") {
            AppUninstall.makeAlert(role: .host, signOut: .notSignedIn)
        }
        // What stayed behind, listed with full paths (DKS-600).
        try await Snapshot.takeAlert("host-prompt-10-uninstall-leftovers", app: "Host") {
            AppUninstall.makeLeftoversNotice(AlertSnapshots.leftovers) { _ in }
        }
    }

    /// Something of each kind that can stay behind.
    static let leftovers: [UninstallLeftover] = {
        let home = URL(filePath: "/Users/dk", directoryHint: .isDirectory)
        let report = UninstallReport(failedItems: AppUninstall.items(for: .host), appTrashed: false)
        return AppUninstaller(
            role: .host, homeDirectory: home, appBundle: URL(filePath: "/Applications/MacDesktop Host.app"),
            keychain: NoKeychain(), preferences: NoPreferences(), fileSystem: NoFileSystem(), loginItem: NoLoginItem()
        ).leftovers(in: report)
    }()

    /// Only builds `leftovers`: it removes nothing.
    private struct NoKeychain: UninstallKeychain { func delete(_ item: KeychainItem) -> Bool { false } }
    private struct NoPreferences: UninstallPreferences { func removeDomain(_ domain: String) {} }
    private struct NoFileSystem: UninstallFileSystem {
        func removeItem(at url: URL) throws { throw CocoaError(.fileWriteNoPermission) }
        func moveToTrash(_ url: URL) throws { throw CocoaError(.fileWriteNoPermission) }
    }
    private struct NoLoginItem: UninstallLoginItem { func unregister() throws { throw CocoaError(.fileWriteNoPermission) } }

    @Test func controllerAlerts() async throws {
        try await Snapshot.takeAlert("controller-prompt-1-sign-out", app: "Controller") {
            ControllerAccountText.makeSignOutAlert()
        }
        try await Snapshot.takeAlert("controller-prompt-2-remove-shared-host", app: "Controller") {
            RemoveSharedHostText.makeAlert(hostName: "老张的 Mac mini")
        }
        try await Snapshot.takeAlert("controller-prompt-3-uninstall", app: "Controller") {
            AppUninstall.makeAlert(role: .controller)
        }
    }
}
