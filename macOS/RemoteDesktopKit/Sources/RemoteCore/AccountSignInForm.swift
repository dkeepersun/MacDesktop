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

/// Where the sign-in form keeps the Go service address (DKS-542). Either way it starts behind 「修改 Go 服务地址…」
/// under the fields, and while it is there an address the user typed shows above the button, so it is never hidden.
public enum SignInServerAddress {
    /// The button opens a sheet: the controller's sign-in window, which also opens it after a failed registration.
    /// `override` is the address the user typed; empty means the built-in one.
    case sheet(override: String, edit: () -> Void)
    /// The button turns the address into a third field of the form: the host's setup window. The label column
    /// already has the width of that field's label, so the fields stay put when it opens.
    case field(Binding<String>, isOpen: Bool, open: () -> Void)
}

/// The sign-in form of both apps: the controller's sign-in window (DKS-509) and the host setup window's first step
/// (DKS-510). Email and password are bordered fields with placeholders, and the email field has the focus when the
/// form appears. A failed sign-in shows above the fields (DKS-542).
public struct AccountSignInForm: View {
    @Bindable private var signIn: AccountSignIn
    private let serverAddress: SignInServerAddress
    @State private var draft = AccountSignInDraft()
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case email, password, serverAddress }

    public init(_ signIn: AccountSignIn, serverAddress: SignInServerAddress) {
        self.signIn = signIn
        self.serverAddress = serverAddress
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case let .signedOut(reason?) = signIn.state {
                SignInErrorBanner(reason: reason)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
                row("邮箱") {
                    TextField("邮箱", text: $draft.email, prompt: Text(verbatim: "name@example.com"))
                        .textContentType(.username)
                        .focused($focusedField, equals: .email)
                }
                row("密码") {
                    SecureField("密码", text: $draft.password, prompt: Text("必填"))
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                }
                if let field = openField {
                    row("Go 服务地址") {
                        TextField("Go 服务地址", text: field, prompt: Text(verbatim: ServerAddress.builtIn))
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
            if editButtonAction != nil, let note = Self.serverAddressNote(override: typedAddress) {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                if let edit = editButtonAction {
                    Button(Self.editServerAddressTitle, action: edit)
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
        // `defaultFocus` when the window opens; `onAppear` also when the form appears in a window that is already
        // open, such as the host's after signing out. Back to change the address, it starts in the open field.
        .defaultFocus($focusedField, .email)
        .onAppear { focusedField = openField == nil ? .email : .serverAddress }
        .onChange(of: openField != nil) { _, opened in
            if opened { focusedField = .serverAddress }
        }
    }

    /// The address field, while it is part of the form.
    private var openField: Binding<String>? {
        if case let .field(address, isOpen: true, _) = serverAddress { address } else { nil }
    }

    /// What 「修改 Go 服务地址…」 does, while the address is behind it.
    private var editButtonAction: (() -> Void)? {
        switch serverAddress {
        case let .sheet(_, edit): edit
        case let .field(_, isOpen, open): isOpen ? nil : open
        }
    }

    private var typedAddress: String {
        switch serverAddress {
        case let .sheet(override, _): override
        case let .field(address, _, _): address.wrappedValue
        }
    }

    /// The label column is trailing, like the labels of a macOS form, so the fields line up; with an address
    /// field to come, it keeps room for that label. With the labels hidden, the field itself carries its label for
    /// VoiceOver.
    private func row(_ title: LocalizedStringKey, @ViewBuilder field: () -> some View) -> some View {
        GridRow {
            ZStack(alignment: .trailing) {
                if case .field = serverAddress { Text("Go 服务地址").hidden() }
                Text(title)
            }
            .gridColumnAlignment(.trailing)
            .accessibilityHidden(true)
            field()
                .accessibilityLabel(Text(title))
        }
    }

    /// Shown under the fields: where an account comes from.
    nonisolated public static let accountNote = "账号由管理员在 Go 服务的管理台开通。还没有账号，请联系管理员。"
    /// The button that opens the Go service address, here and after a failed registration.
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
