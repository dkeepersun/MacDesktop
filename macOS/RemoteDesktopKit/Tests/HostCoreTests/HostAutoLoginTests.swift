@testable import HostCore
import Foundation
import Testing

@Test @MainActor func autoLoginCheckPassesWhenThisUserLogsInAutomatically() {
    var opened: [URL] = []
    let check = HostAutoLogin(currentUser: "dk", readAutoLoginUser: { "dk" }, openSettings: { opened.append($0) })

    #expect(check.isEnabled)
    #expect(check.detail == "已设置开机自动登录「dk」，Mac mini 重启后会自动登录并启动主机。")
    #expect(check.settingsButtonTitle == nil)
    #expect(opened.isEmpty)
}

@Test @MainActor func autoLoginCheckExplainsHowToTurnItOn() {
    var opened: [URL] = []
    let check = HostAutoLogin(currentUser: "dk", readAutoLoginUser: { nil }, openSettings: { opened.append($0) })

    #expect(!check.isEnabled)
    #expect(check.detail.hasPrefix("没有设置开机自动登录。Mac mini 重启后会停在登录窗口，主机不会运行。"))
    #expect(check.settingsButtonTitle == "打开用户与群组设置")
    check.openSettings()
    #expect(opened == [URL(string: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension")!])
}

@Test @MainActor func autoLoginForAnotherUserDoesNotStartThisHost() {
    let check = HostAutoLogin(currentUser: "dk", readAutoLoginUser: { "guest" }, openSettings: { _ in })

    #expect(!check.isEnabled)
    #expect(check.detail.hasPrefix("开机自动登录的是「guest」，不是运行主机的「dk」。"))
    #expect(check.settingsButtonTitle == "打开用户与群组设置")
}

@Test @MainActor func autoLoginCheckRereadsTheSettingOnRefresh() {
    var user: String?
    let check = HostAutoLogin(currentUser: "dk", readAutoLoginUser: { user }, openSettings: { _ in })
    #expect(!check.isEnabled)

    user = "dk"
    check.refresh()
    #expect(check.isEnabled)
}
