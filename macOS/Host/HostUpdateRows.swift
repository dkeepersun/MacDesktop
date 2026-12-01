import AppKit
import HostCore
import RemoteCore
import SwiftUI

/// The menu's 「更新」 row and 「立即安装」 (DKS-504), in the app's group of the menu (DKS-547).
struct HostUpdateRows: View {
    let updates: HostUpdates

    var body: some View {
        HostMenuStatusLabel(title: "更新", problem: updates.hasProblem) {
            Text(updates.menuDetail).foregroundStyle(.secondary)
        }
        .hostMenuRow()
        if updates.canInstallNow {
            Button("立即安装", action: installNow)
        }
    }

    private func installNow() {
        guard updates.installNow() == .needsConfirmation, ConfirmationAlert.confirm(Self.makeAlert()) else { return }
        updates.installNowEndingSession()
    }

    /// Asked only during a session, which installing ends: 「取消」 is the default button and 「结束会话并安装」 is red
    /// (DKS-548 H1).
    @MainActor static func makeAlert(cancelTitle: String = "取消") -> NSAlert {
        ConfirmationAlert.make(message: "现在安装更新？", information: "会结束当前会话。主机装好后自动重新打开，几十秒后重新上线。",
                               action: "结束会话并安装", cancelTitle: cancelTitle)
    }
}

/// In the host window's banners while the app sits where this user cannot replace it, which the menu marks
/// (DKS-521, DKS-547).
struct HostUpdateLocationNotice: View {
    let updates: HostUpdates

    var body: some View {
        if updates.needsAttention {
            HostWindowBanner("自动更新装不上") {
                Text(updates.menuDetail)
            }
        }
    }
}
