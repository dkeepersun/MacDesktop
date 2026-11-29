import SwiftUI

/// What the sign-in form holds, and what submitting it sends. Accounts are created by the admin in the admin
/// console (ADR 0005), so the form only signs in.
public struct AccountSignInDraft: Equatable, Sendable {
    public var email = ""
    public var password = ""

    public init() {}

    public var canSubmit: Bool {
        !trimmedEmail.isEmpty && !password.isEmpty
    }

    @MainActor public func submit(to signIn: AccountSignIn) async {
        guard canSubmit else { return }
        await signIn.signIn(email: trimmedEmail, password: password)
    }

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The email-and-password sign-in form of the host's setup window. The controller's sign-in window (DKS-509) has its
/// own form with the Go service address on top, built on `AccountSignInDraft` and `accountNote`.
public struct AccountSignInForm: View {
    @Bindable private var signIn: AccountSignIn
    @State private var draft = AccountSignInDraft()

    public init(_ signIn: AccountSignIn) {
        self.signIn = signIn
    }

    public var body: some View {
        Form {
            TextField("邮箱", text: $draft.email)
                .textContentType(.username)
            SecureField("密码", text: $draft.password)
                .textContentType(.password)
            Text(Self.accountNote)
                .font(.caption)
                .foregroundStyle(.secondary)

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
                Button("登录", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(signIn.isWorking || !draft.canSubmit)
            }
        }
        .formStyle(.grouped)
    }

    /// Shown under the fields: where an account comes from.
    public static let accountNote = "账号由管理员在 Go 服务的管理台开通。还没有账号，请联系管理员。"

    private func submit() {
        guard !signIn.isWorking else { return }
        let draft = draft
        Task { await draft.submit(to: signIn) }
    }
}
