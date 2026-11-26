import SwiftUI
import Testing

@Test @MainActor func permissionGuideFitsWrappedTextAndAdditionalRowsAtFixedWidth() {
    let compactGuide = NSHostingController(rootView: HostWindowLayout.permissionGuide(
        Text("主机权限设置")
    ))
    let expandedGuide = NSHostingController(rootView: HostWindowLayout.permissionGuide(
        VStack(alignment: .leading) {
            Text(String(repeating: "请在系统设置中授予主机屏幕录制和辅助功能权限。", count: 6))
            Button("重启主机") {}
        }
    ))
    let smallProposal = CGSize(width: 50, height: 50)
    let compactSize = compactGuide.sizeThatFits(in: smallProposal)
    let expandedSize = expandedGuide.sizeThatFits(in: smallProposal)

    #expect(compactSize.width == 420)
    #expect(expandedSize.width == 420)
    #expect(expandedSize.height > compactSize.height)
    #expect(expandedSize == expandedGuide.sizeThatFits(in: CGSize(width: 420, height: 1000)))
}

@Test @MainActor func menuPanelEnforcesMinimumWidthAndAllowsWiderContent() {
    let compactPanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text("主机")
    ))
    let widePanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text("控制端").frame(width: 360)
    ))

    #expect(compactPanel.sizeThatFits(in: CGSize(width: 50, height: 100)).width == 280)
    #expect(widePanel.sizeThatFits(in: CGSize(width: 500, height: 100)).width >= 360)
}
