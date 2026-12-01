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

/// Like a menu, the panel keeps one width and a long detail wraps onto more lines (DKS-547).
@Test @MainActor func menuPanelKeepsItsWidthAndWrapsLongDetails() {
    let compactPanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text("主机")
    ))
    let longPanel = NSHostingController(rootView: HostWindowLayout.menuPanel(
        Text(String(repeating: "连不上 · 网络连接已中断，请检查本机网络。", count: 4))
    ))
    let compact = compactPanel.sizeThatFits(in: CGSize(width: 50, height: 100))
    let long = longPanel.sizeThatFits(in: CGSize(width: 900, height: 1000))

    #expect(compact.width == 320)
    #expect(long.width == 320)
    #expect(long.height > compact.height * 2)
}
