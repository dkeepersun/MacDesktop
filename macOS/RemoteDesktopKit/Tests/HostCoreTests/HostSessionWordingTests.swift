@testable import HostCore
import RemoteCore
import Testing

// DKS-541: the host speaks about the controller, not as the controller does about「你」.

@Test(arguments: [
    (DisconnectReason.controllerDisconnected, "控制端断开了会话"),
    (.peerEnded, "会话已结束"),
    (.hostDisconnected, "会话已结束"),
    (.hostEndedSession, "会话已结束"),
    (.hostUpdating, "会话已结束"),
    (.networkInterrupted, "已断开（网络中断）"),
])
func theHostSaysHowASessionEnded(reason: DisconnectReason, label: String) {
    #expect(HostSessionState.disconnected(reason).label == label)
}

@Test func aClosedInputChannelSaysTheControllerCannotOperateThisMacForNow() {
    let row = HostSessionState.inputChannelClosed(installationID: "controller-1")
        .menuRow(controller: "dk 的 MacBook Pro", elapsed: .seconds(60), installationID: "controller-1")
    #expect(row.detail == "dk 的 MacBook Pro 暂时不能操作这台 Mac")
    #expect(row.action == .showSessionRecovery("画面可能还在共享。断开后，对方可以从控制端重新连接。",
                                               disconnectInstallationID: "controller-1"))
}
