import SwiftUI

/// What the sign-in form holds, and what submitting it sends.
public struct AccountSignInDraft: Equatable, Sendable {
    public var email = ""
    public var password = ""
    public var inviteCode = ""
    public var registering = false

    public init() {}

    /// Registering asks for an invite code: one from the owner, or the owner setup code on a new Go service.
    public var showsInviteCode: Bool { registering }

    /// The invite code stays optional: a local Go service without a data directory or access key registers the
    /// first account without one, and otherwise answers `inviteRequired`, which the form shows.
    public var canSubmit: Bool {
        !trimmedEmail.isEmpty && !password.isEmpty
    }

    @MainActor public func submit(to signIn: AccountSignIn) async {
        guard canSubmit else { return }
        if registering {
            await signIn.register(email: trimmedEmail, password: password, inviteCode: trimmedInviteCode)
        } else {
            await signIn.signIn(email: trimmedEmail, password: password)
        }
    }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedInviteCode: String { inviteCode.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The email-and-password form for signing in or registering, used by the host's setup window and the controller.
public struct AccountSignInForm: View {
    @Bindable private var signIn: AccountSignIn
    @State private var draft = AccountSignInDraft()

    public init(_ signIn: AccountSignIn) {
        self.signIn = signIn
    }

    public var body: some View {
        Form {
            Picker("", selection: $draft.registering) {
                Text("登录").tag(false)
                Text("注册新账号").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField("邮箱", text: $draft.email)
                .textContentType(.username)
            SecureField("密码", text: $draft.password)
                .textContentType(draft.registering ? .newPassword : .password)
            if draft.showsInviteCode {
                TextField("邀请码", text: $draft.inviteCode)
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
                Button(draft.registering ? "注册并登录" : "登录", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(signIn.isWorking || !draft.canSubmit)
            }
        }
        .formStyle(.grouped)
    }

    private func submit() {
        guard !signIn.isWorking else { return }
        let draft = draft
        Task { await draft.submit(to: signIn) }
    }
}
