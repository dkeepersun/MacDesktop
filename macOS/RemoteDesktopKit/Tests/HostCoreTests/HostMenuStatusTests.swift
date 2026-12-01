@testable import HostCore
import RemoteCore
import Testing

// DKS-547: the menu bar panel's session row and its list of permissions.

/// G2: the controller's name has a line of its own; the alert's title still reads both on one line.
@Test func theSessionRowPutsTheControllerOnItsOwnLine() {
    let row = HostSessionState.direct.menuRow(controller: "dk 的 MacBook Pro", elapsed: .seconds(25 * 60),
                                              roundTripMilliseconds: 12)
    #expect(row.subject == "dk 的 MacBook Pro")
    #expect(row.status == "直连 · 12 ms · 已连接 25 分钟")
    #expect(row.detail == "dk 的 MacBook Pro · 直连 · 12 ms · 已连接 25 分钟")

    let connecting = HostSessionState.connecting.menuRow(controller: nil, elapsed: .zero)
    #expect(connecting.subject == "未知控制端")
    #expect(connecting.status == "连接中")

    let interrupted = HostSessionState.relay.menuRow(controller: "工作电脑", elapsed: .zero,
                                                     captureInterruption: .screenRecordingRevoked)
    #expect(interrupted.subject == "工作电脑")
    #expect(interrupted.detail == "工作电脑 · \(HostCaptureInterruption.screenRecordingRevoked.title)")
}

/// A sentence about the controller (DKS-541), or no controller at all, stays one line.
@Test func sentencesAndIdleRowsHaveNoSubject() {
    #expect(HostSessionState.idle.menuRow(controller: "工作电脑", elapsed: .zero).subject == nil)
    let closed = HostSessionState.inputChannelClosed(installationID: "controller-1")
        .menuRow(controller: "工作电脑", elapsed: .zero)
    #expect(closed.subject == nil)
    #expect(closed.status == "工作电脑 暂时不能操作这台 Mac")
    #expect(HostSessionState.disconnected(.networkInterrupted).menuRow(controller: "工作电脑", elapsed: .zero)
        .subject == nil)
}

/// G3: the permissions are listed only while one needs the user, not while one is being checked.
@Test func thePermissionsNeedTheUserOnlyWithAProblem() {
    let cases: [(HostPermissions, PermissionStatus, Bool)] = [
        (HostPermissions(screenRecording: .available, accessibility: true), .enabled, false),
        (HostPermissions(screenRecording: .missing, accessibility: true), .enabled, true),
        (HostPermissions(screenRecording: .available, accessibility: false), .enabled, true),
        (HostPermissions(screenRecording: .needsRestart, accessibility: true), .enabled, true),
        (HostPermissions(screenRecording: .available, accessibility: true), .disabled, true),
        (HostPermissions(screenRecording: .checking, accessibility: true), .enabled, false),
        (HostPermissions(screenRecording: .available, accessibility: true), .checking, false),
    ]
    for (permissions, notification, needUser) in cases {
        #expect(permissions.needUser(notification: notification) == needUser, "\(permissions) \(notification)")
    }
}
