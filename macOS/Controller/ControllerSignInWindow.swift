import ControllerCore
import RemoteCore
import SwiftUI

/// The window the controller opens first (DKS-509). It signs in and registers with the Go service; the main window
/// opens only after that worked. What it shows follows `ControllerSessionEngine.startupPhase`.
struct ControllerSignInWindow: View {
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    /// 「检查更新…」 when the Go service refuses this version (DKS-543).
    let updates: ControllerUpdates
    /// The Go service address the user typed; empty means the built-in one.
    let serverAddress: String
    /// Saves a new address and registers there.
    let saveServerAddress: (String) -> Void
    @State private var editsServerAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch controller.startupPhase {
            case .signIn:
                signInForm
            case .connecting, .ready:
                connecting
            case let .failed(failure):
                failed(failure)
            }
        }
        .padding(20)
        .frame(width: 420)
        .sheet(isPresented: $editsServerAddress) {
            ServerAddressSettings(controller: controller, serverAddress: serverAddress) { address in
                saveServerAddress(address)
                editsServerAddress = false
            } cancel: {
                editsServerAddress = false
            }
            .frame(width: 440)
        }
    }

    /// Title, explanation and form share the left edge (DKS-542). The Go service address opens the same sheet as
    /// after a failed registration; the form shows an address the user typed above the button.
    @ViewBuilder private var signInForm: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("登录账号").font(.headline)
            Text("登录后才能看到并连接同一账号下的主机。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        AccountSignInForm(account, serverAddress: .sheet(override: serverAddress) { editsServerAddress = true })
    }

    /// While it registers, the way out stays in reach: another address or another account (DKS-543).
    private var connecting: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在连接 Go 服务…")
                .font(.headline)
            Text(verbatim: ServerAddress.resolve(override: serverAddress))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 16) {
                Button(AccountSignInForm.editServerAddressTitle) { editsServerAddress = true }
                // `connecting` always has a credential.
                Button("退出登录") { Task { await controller.signOut() } }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    private func failed(_ failure: ServerConnectionFailure) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(failure.startupTitle, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
            Text(failure.startupExplanation)
                .fixedSize(horizontal: false, vertical: true)
            if let signedIn = account.credential {
                Text(verbatim: "账号 \(signedIn.email) · \(ServerAddress.resolve(override: serverAddress))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Button(AccountSignInForm.editServerAddressTitle) { editsServerAddress = true }
                if account.credential != nil {
                    // For example to sign in with another account when this one keeps being refused.
                    Button("退出登录") { Task { await controller.signOut() } }
                }
                Spacer()
                if failure.needsAppUpdate {
                    // Only an update helps; 「重试」 stays for a Go service that was rolled back (DKS-543).
                    Button("重试", action: controller.retryConnection)
                    Button("检查更新…", action: updates.checkForUpdates)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!updates.canCheckForUpdates)
                        .help(updates.unavailableReason ?? "")
                } else {
                    Button("重试", action: controller.retryConnection)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
    }
}

/// Only the Go service address, with 「测试连接」. The sign-in window edits it here, it is all the settings show
/// before signing in (DKS-509), and 「修改…」 in the settings opens it after signing in (DKS-546).
struct ServerAddressSettings: View {
    let controller: ControllerSessionEngine
    @State var serverAddress: String
    var note = "留空使用内置地址。其他设置登录后才能打开。"
    let save: (String) -> Void
    var cancel: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ServerAddressField(controller: controller, address: $serverAddress, name: controller.name)
                } header: {
                    Text("Go 服务")
                } footer: {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            // The buttons sit under the form, right-aligned and without a group background (DKS-542).
            HStack {
                Spacer()
                if let cancel {
                    Button("取消", action: cancel)
                        .keyboardShortcut(.cancelAction)
                }
                Button("保存") { save(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
    }
}
