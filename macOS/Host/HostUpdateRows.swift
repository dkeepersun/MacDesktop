import AppKit
import HostCore
import SwiftUI

/// The menu's 「更新」 row and 「立即安装」 (DKS-504).
struct HostUpdateRows: View {
    let updates: HostUpdates

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(updates.hasProblem ? Color.red : Color.green)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text("更新").fixedSize()
                Text(updates.menuDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if updates.canInstallNow {
                Button("立即安装", action: installNow)
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    private func installNow() {
        guard updates.installNow() == .needsConfirmation else { return }
        let alert = NSAlert()
        alert.messageText = "现在安装更新？"
        alert.informativeText = "会结束当前会话。主机装好后自动重新打开，几十秒后重新上线。"
        alert.addButton(withTitle: "结束会话并安装")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        updates.installNowEndingSession()
    }
}

/// In the host window while the app sits where this user cannot replace it, which the menu marks (DKS-521).
struct HostUpdateLocationNotice: View {
    let updates: HostUpdates

    var body: some View {
        if updates.needsAttention {
            VStack(alignment: .leading, spacing: 8) {
                Label("自动更新装不上", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(updates.menuDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
