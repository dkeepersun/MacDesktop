import SwiftUI

@MainActor
enum HostWindowLayout {
    static func permissionGuide<Content: View>(_ content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(width: 420, alignment: .leading)
    }

    static func menuPanel<Content: View>(_ content: Content) -> some View {
        content
            .padding()
            .frame(minWidth: 280, alignment: .leading)
    }
}
