import SwiftUI

public struct PermissionRow<Action: View>: View {
    private let title: String
    private let status: PermissionStatus
    private let action: Action

    public init(_ title: String, status: PermissionStatus, @ViewBuilder action: () -> Action) {
        self.title = title
        self.status = status
        self.action = action()
    }

    public var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                // Reads at 4.5:1 in the setup window (DKS-548 I1).
                Text(status.label)
                    .foregroundStyle(Color.noteText)
            }
            .accessibilityElement(children: .combine)
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            action
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var color: Color {
        switch status {
        case .enabled: .green
        case .disabled, .needsRestart, .captureFailed: .red
        case .checking, .sessionOnly: .gray
        }
    }
}
