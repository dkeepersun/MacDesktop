@testable import HostCore
import Testing

// DKS-547: the setup window's progress line, its done steps and the step whose button is prominent.

private func progress(
    signedIn: Bool = true, permissions: Bool = true, launchAtLogin: Bool = true, autoLogin: Bool = true,
    screenLockOff: Bool = true, connected: Bool = true
) -> HostSetupProgress {
    HostSetupProgress(signedIn: signedIn, permissionsGranted: permissions, launchesAtLogin: launchAtLogin,
                      logsInAutomatically: autoLogin, screenLockOff: screenLockOff, goServiceConnected: connected)
}

/// The headline counts every step left, the recommended ones too.
@Test func theHeadlineCountsTheStepsLeft() {
    let toDo = progress(permissions: false, autoLogin: false, screenLockOff: false)
    #expect(toDo.headline == "还差 3 步")
    #expect(toDo.done == [.signIn, .launchAtLogin])
    #expect(!toDo.isReady)
    #expect(toDo.note == "做完下面的步骤，控制端登录同一账号就能连接这台 Mac。")
    #expect(progress(launchAtLogin: false).headline == "还差 1 步")
}

/// Automatic login and the screen lock never keep the host from being ready (DKS-271): the note suggests them.
@Test func theRecommendedStepsLeftDoNotKeepTheHostFromBeingReady() {
    let recommended = progress(autoLogin: false, screenLockOff: false)
    #expect(recommended.isReady)
    #expect(recommended.headline == "主机已就绪")
    #expect(recommended.remaining == 2)
    #expect(recommended.current == .autoLogin)
    #expect(recommended.note == "控制端登录同一账号即可连接。建议也做完剩下的 2 步，免得 Mac mini 重启或锁屏后用不了。")
}

@Test func everyStepDoneAndOnlineIsReady() {
    let ready = progress()
    #expect(ready.remaining == 0)
    #expect(ready.current == nil)
    #expect(ready.isReady)
    #expect(ready.headline == "主机已就绪")
    #expect(ready.note == "控制端登录同一账号即可连接。")
}

/// The host lost the Go service after setting up: the steps stay done, but it is not ready.
@Test func everyStepDoneButOfflineIsNotReady() {
    let offline = progress(connected: false)
    #expect(offline.remaining == 0)
    #expect(!offline.isReady)
    #expect(offline.headline == "设置已完成")
    #expect(offline.note == "主机连上 Go 服务后，控制端登录同一账号即可连接。")
    let offlineWithStepsLeft = progress(screenLockOff: false, connected: false)
    #expect(!offlineWithStepsLeft.isReady)
    #expect(offlineWithStepsLeft.headline == "还差 1 步")
    #expect(offlineWithStepsLeft.note == offline.note)
}

/// Signed out, the window shows only step 1: none counts as done, even what the Mac has set up already.
@Test func beforeSigningInNoStepIsDone() {
    let signedOut = progress(signedIn: false)
    #expect(signedOut.done.isEmpty)
    #expect(signedOut.headline == "还差 5 步")
    #expect(signedOut.current == .signIn)
    #expect(!signedOut.isReady)
    // The sign-in step itself says the rest comes after it.
    #expect(signedOut.note == nil)
}

@Test func theCurrentStepIsTheFirstOneNotDone() {
    #expect(progress(permissions: false, screenLockOff: false).current == .permissions)
    #expect(progress(launchAtLogin: false, autoLogin: false).current == .launchAtLogin)
    #expect(progress(screenLockOff: false).current == .screenLock)
}
