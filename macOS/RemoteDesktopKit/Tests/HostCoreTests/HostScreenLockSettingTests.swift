@testable import HostCore
import Foundation
import Testing

/// What `sysadminctl -screenLock status` prints on macOS 27, log prefix included.
private func sysadminctlOutput(_ status: String) -> String {
    "2026-11-29 15:32:28.537 sysadminctl[72079:19281163] \(status)\n"
}

@Test @MainActor func screenLockCheckPassesWhenNoPasswordIsRequired() async {
    var opened: [URL] = []
    let check = HostScreenLockSetting(
        readStatus: { sysadminctlOutput("screenLock is off") }, openSettings: { opened.append($0) }
    )
    await check.refresh()

    #expect(check.isOff)
    #expect(check.detail == "显示器关闭或屏幕保护程序启动后不需要密码，Mac mini 不会自动锁屏。")
    #expect(check.settingsButtonTitle == nil)
    #expect(opened.isEmpty)
}

@Test @MainActor func screenLockCheckExplainsHowToStopTheMacMiniLocking() async {
    let cases = [
        ("screenLock delay is immediate", "显示器关闭或屏幕保护程序启动后立即需要密码。"),
        ("screenLock delay is 300 seconds", "显示器关闭或屏幕保护程序启动 5 分钟后需要密码。"),
        ("screenLock delay is 5 seconds", "显示器关闭或屏幕保护程序启动 5 秒后需要密码。"),
    ]
    for (status, summary) in cases {
        var opened: [URL] = []
        let check = HostScreenLockSetting(
            readStatus: { sysadminctlOutput(status) }, openSettings: { opened.append($0) }
        )
        await check.refresh()

        #expect(!check.isOff)
        #expect(check.detail.hasPrefix(summary + "Mac mini 锁屏后控制端看不到画面，也无法远程解锁。"))
        #expect(check.detail.hasSuffix(
            "请在「锁屏」里把「屏幕保护程序启动或显示器关闭后需要密码」设为「永不」，并关掉自动锁屏（「不活跃时启动屏幕保护程序」也设为「永不」）。"
        ))
        #expect(check.settingsButtonTitle == "打开锁屏设置")
        check.openSettings()
        #expect(opened == [URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")!])
    }
}

@Test @MainActor func unreadableScreenLockSettingStillExplainsWhatToSet() async {
    for output in [nil, sysadminctlOutput("Unknown state for screenLock (foo)"), ""] {
        let check = HostScreenLockSetting(readStatus: { output }, openSettings: { _ in })
        await check.refresh()

        #expect(!check.isOff)
        #expect(check.detail.hasPrefix("读不到锁屏设置。Mac mini 锁屏后控制端看不到画面，也无法远程解锁。"))
        #expect(check.settingsButtonTitle == "打开锁屏设置")
    }
}

@Test @MainActor func screenLockCheckRereadsTheSettingOnRefresh() async {
    var status = "screenLock delay is immediate"
    let check = HostScreenLockSetting(readStatus: { sysadminctlOutput(status) }, openSettings: { _ in })
    #expect(!check.isOff, "Nothing is known before the first read")
    await check.refresh()
    #expect(!check.isOff)

    status = "screenLock is off"
    await check.refresh()
    #expect(check.isOff)
}
