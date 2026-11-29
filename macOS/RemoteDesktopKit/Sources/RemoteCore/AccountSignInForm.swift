import SwiftUI

/// The email-and-password form for signing in or registering, used by the host's setup window and the controller.
public struct AccountSignInForm: View {
    @Bindable private var signIn: AccountSignIn
    @State private var email = ""
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var registering = false

    public init(_ signIn: AccountSignIn) {
        self.signIn = signIn
    }

    public var body: some View {
        Form {
            Picker("", selection: $registering) {
                Text("登录").tag(false)
                Text("注册新账号").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField("邮箱", text: $email)
                .textContentType(.username)
            SecureField("密码", text: $password)
                .textContentType(registering ? .newPassword : .password)
            if registering {
                TextField("邀请码", text: $inviteCode)
                Text("向机主要邀请码。Go 服务上还没有账号时，填机主设置码，注册的账号成为机主。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if case let .signedOut(reason?) = signIn.state {
                Text(reason)
                    .foregroundStyle(.red)
                    .accessibilityLabel("出错：\(reason)")
            }

            HStack {
                Spacer()
                if signIn.isWorking {
                    ProgressView().controlSize(.small)
                }
                Button(registering ? "注册并登录" : "登录", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .formStyle(.grouped)
    }

    private var canSubmit: Bool {
        !signIn.isWorking && !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty &&
            (!registering || !inviteCode.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private func submit() {
        guard canSubmit else { return }
        let email = email, password = password, inviteCode = inviteCode, registering = registering
        Task {
            if registering {
                await signIn.register(email: email, password: password, inviteCode: inviteCode)
            } else {
                await signIn.signIn(email: email, password: password)
            }
        }
    }
}
