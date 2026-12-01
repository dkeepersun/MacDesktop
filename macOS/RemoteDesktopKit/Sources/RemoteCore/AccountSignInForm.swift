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

/// The sign-in form of both apps: the controller's sign-in window (DKS-509) and the host setup window's first step
/// (DKS-510). Email and password are bordered fields with placeholders, and the email field has the focus when the
/// form appears. A failed sign-in shows above the fields (DKS-542).
///
/// The Go service address sits behind 「修改 Go 服务地址…」 under the fields. While it is collapsed, an address the
/// user typed shows above the button, so it is never hidden. The controller opens its address sheet from the
/// button; the host passes `serverAddress` once the button was clicked, and the address becomes a third field.
public struct AccountSignInForm: View {
    @Bindable private var signIn: AccountSignIn
    private let serverAddressOverride: String
    private let serverAddress: Binding<String>?
    private let editServerAddress: (() -> Void)?
    @State private var draft = AccountSignInDraft()
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case email, password, serverAddress }

    /// - Parameters:
    ///   - serverAddressOverride: the address the user typed; empty means the built-in one.
    ///   - serverAddress: when set, the address is a field of the form.
    ///   - editServerAddress: what 「修改 Go 服务地址…」 does; without it the form shows neither the button nor the
    ///     typed address.
    public init(_ signIn: AccountSignIn, serverAddressOverride: String, serverAddress: Binding<String>? = nil,
                editServerAddress: (() -> Void)? = nil) {
        self.signIn = signIn
        self.serverAddressOverride = serverAddressOverride
        self.serverAddress = serverAddress
        self.editServerAddress = editServerAddress
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case let .signedOut(reason?) = signIn.state {
                SignInErrorBanner(reason: reason)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
                row("邮箱") {
                    TextField("邮箱", text: $draft.email, prompt: Text(verbatim: Self.emailPrompt))
                        .textContentType(.username)
                        .focused($focusedField, equals: .email)
                }
                row("密码") {
                    SecureField("密码", text: $draft.password, prompt: Text(Self.passwordPrompt))
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                }
                if let serverAddress {
                    row("Go 服务地址") {
                        TextField("Go 服务地址", text: serverAddress, prompt: Text(verbatim: ServerAddress.builtIn))
                            .focused($focusedField, equals: .serverAddress)
                            .disabled(signIn.isWorking)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            Text(Self.accountNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if editServerAddress != nil, let note = Self.serverAddressNote(override: serverAddressOverride) {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                if let editServerAddress {
                    Button(Self.editServerAddressTitle, action: editServerAddress)
                        .disabled(signIn.isWorking)
                }
                Spacer()
                if signIn.isWorking {
                    ProgressView().controlSize(.small)
                }
                Button("登录", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(signIn.isWorking || !draft.canSubmit)
            }
        }
        .defaultFocus($focusedField, .email)
        .onAppear { focusedField = .email }
        .onChange(of: serverAddress != nil) { _, shown in
            // 「修改 Go 服务地址…」 moves on to the field it reveals.
            if shown { focusedField = .serverAddress }
        }
    }

    /// The label column is trailing, like the labels of a macOS form, so the fields line up. With the labels
    /// hidden, the field itself carries its label for VoiceOver.
    private func row(_ title: LocalizedStringKey, @ViewBuilder field: () -> some View) -> some View {
        GridRow {
            Text(title)
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            field()
                .accessibilityLabel(Text(title))
        }
    }

    /// Shown under the fields: where an account comes from.
    nonisolated public static let accountNote = "账号由管理员在 Go 服务的管理台开通。还没有账号，请联系管理员。"
    /// The placeholders of the fields (DKS-542).
    nonisolated public static let emailPrompt = "name@example.com"
    nonisolated public static let passwordPrompt = "必填"
    nonisolated public static let editServerAddressTitle = "修改 Go 服务地址…"

    /// What the collapsed form says about the Go service: the address the user typed, nothing for the built-in one.
    nonisolated public static func serverAddressNote(override: String) -> String? {
        let address = override.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? nil : "Go 服务：\(address)"
    }

    private func submit() {
        guard !signIn.isWorking else { return }
        let draft = draft
        Task { await draft.submit(to: signIn) }
    }
}

/// A failed sign-in, above the fields: an icon and the reason on a tinted strip (DKS-542).
private struct SignInErrorBanner: View {
    let reason: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(reason)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("出错：\(reason)")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}
