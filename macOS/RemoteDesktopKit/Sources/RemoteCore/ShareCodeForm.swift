import SwiftUI

/// The controller's "connect with a share code" form (DKS-488): someone without an account types the code the
/// host's owner gave them and sees that one host.
public struct ShareCodeForm: View {
    @Bindable private var signIn: AccountSignIn
    @State private var code = ""

    public init(_ signIn: AccountSignIn) {
        self.signIn = signIn
    }

    public var body: some View {
        Form {
            TextField("分享码", text: $code, prompt: Text(verbatim: "XXXX-XXXX-XXXX"))
                .font(.body.monospaced())
                .onSubmit(connect)
            Text(Self.note)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("用分享码连接", action: connect)
                    .disabled(signIn.isWorking || code.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .formStyle(.grouped)
    }

    /// Shown under the field: where a share code comes from and what it gives.
    public static let note = "没有账号也可以连接：请主机的主人在主机设置里生成分享码发给你。分享码只能连接那一台主机。"

    private func connect() {
        guard !signIn.isWorking else { return }
        if signIn.useShareCode(code) { code = "" }
    }
}
