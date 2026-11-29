import ControllerCore
import RemoteCore
import SwiftUI

/// The window the controller opens first (DKS-509). It signs in and registers with the Go service; the main window
/// opens only after that worked. What it shows follows `ControllerSessionEngine.startupPhase`.
struct ControllerSignInWindow: View {
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    /// The Go service address the user typed; empty means the built-in one.
    let serverAddress: String
    /// Saves a new address and registers there.
    let saveServerAddress: (String) -> Void
    @State private var editsServerAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch controller.startupPhase {
            case .signIn:
                SignInForm(account: account, serverAddress: serverAddress, saveServerAddress: saveServerAddress)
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
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    private func failed(_ failure: ServerConnectionFailure) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("连不上 Go 服务", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
            Text(failure.startupExplanation)
                .fixedSize(horizontal: false, vertical: true)
            if let account = account.credential {
                Text(verbatim: "账号 \(account.email) · \(ServerAddress.resolve(override: serverAddress))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                Button("修改服务器地址…") { editsServerAddress = true }
                Spacer()
                Button("重试", action: controller.retryConnection)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
    }
}

/// The Go service address, email and password. Signing in first saves an edited address, so the sign-in goes there.
private struct SignInForm: View {
    let account: AccountSignIn
    @State private var address: String
    @State private var draft = AccountSignInDraft()
    let saveServerAddress: (String) -> Void

    init(account: AccountSignIn, serverAddress: String, saveServerAddress: @escaping (String) -> Void) {
        self.account = account
        _address = State(initialValue: serverAddress)
        self.saveServerAddress = saveServerAddress
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("登录账号").font(.headline)
            Text("登录后才能看到并连接同一账号下的主机。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        Form {
            TextField("Go 服务地址", text: $address, prompt: Text(ServerAddress.builtIn))
            TextField("邮箱", text: $draft.email)
                .textContentType(.username)
            SecureField("密码", text: $draft.password)
                .textContentType(.password)
            Text(AccountSignInForm.accountNote)
                .font(.caption)
                .foregroundStyle(.secondary)
            if case let .signedOut(reason?) = account.state {
                Text(reason)
                    .foregroundStyle(.red)
                    .accessibilityLabel("出错：\(reason)")
            }
            HStack {
                Spacer()
                if account.isWorking {
                    ProgressView().controlSize(.small)
                }
                Button("登录", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(account.isWorking || !draft.canSubmit)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func submit() {
        guard !account.isWorking else { return }
        saveServerAddress(address)
        // The new address may already have a stored credential: then the controller connects with it instead.
        guard account.credential == nil else { return }
        let draft = draft
        Task { await draft.submit(to: account) }
    }
}

/// Only the Go service address, with 「测试连接」(a registration without the credential that only checks the address).
/// The sign-in window edits it here, and it is all the settings show before signing in (DKS-509).
struct ServerAddressSettings: View {
    let controller: ControllerSessionEngine
    @State var serverAddress: String
    let save: (String) -> Void
    var cancel: (() -> Void)?
    @State private var testResult: Result<Void, any Error>? = nil
    @State private var testTask: Task<Void, Never>? = nil

    var body: some View {
        Form {
            Section {
                TextField("Go 服务地址", text: $serverAddress, prompt: Text(ServerAddress.builtIn))
                HStack {
                    Button("测试连接", action: testConnection)
                        .disabled(testTask != nil)
                    if testTask != nil {
                        ProgressView().controlSize(.small)
                    } else if let testResult {
                        switch testResult {
                        case .success:
                            Text("连接成功").foregroundStyle(.green)
                        case let .failure(error):
                            Text("测试失败：\(error.localizedDescription)").foregroundStyle(.red)
                        }
                    }
                }
            } header: {
                Text("Go 服务")
            } footer: {
                Text("留空使用内置地址。其他设置登录后才能打开。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if let cancel {
                    Button("取消", action: cancel)
                        .keyboardShortcut(.cancelAction)
                }
                Button("保存") { save(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .onChange(of: serverAddress) { clearFeedback() }
        .onDisappear { clearFeedback() }
    }

    private func testConnection() {
        let address = ServerAddress.resolve(override: serverAddress)
        let name = controller.name
        testResult = nil
        testTask = Task {
            let result: Result<Void, any Error>
            do {
                try await controller.testConnection(to: address, name: name)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            testResult = result
            testTask = nil
        }
    }

    private func clearFeedback() {
        testTask?.cancel()
        testTask = nil
        testResult = nil
    }
}
