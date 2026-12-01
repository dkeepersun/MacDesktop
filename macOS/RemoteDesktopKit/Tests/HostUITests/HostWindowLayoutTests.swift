import SwiftUI
import Testing

/// The setup window keeps its width; its steps scroll, so it takes any height from its minimum up, and its ideal
/// height, which the app opens it at, is the steps' (DKS-548 I3).
@Test @MainActor func permissionGuideKeepsItsWidthAndScrollsAnyHeight() {
    let compactGuide = NSHostingController(rootView: HostWindowLayout.permissionGuide(
        Text("主机权限设置")
    ))
    let expandedGuide = NSHostingController(rootView: HostWindowLayout.permissionGuide(
        VStack(alignment: .leading) {
            ForEach(0..<12) { _ in
                Text(String(repeating: "请在系统设置中授予主机屏幕录制和辅助功能权限。", count: 6))
            }
            Button("重启主机") {}
        }
    ))
    let compactIdeal = compactGuide.view.fittingSize
    let expandedIdeal = expandedGuide.view.fittingSize

    #expect(compactIdeal.width == HostWindowLayout.setupWidth)
    #expect(expandedIdeal.width == HostWindowLayout.setupWidth)
    #expect(compactIdeal.height == HostWindowLayout.setupMinHeight)
    #expect(expandedIdeal.height > HostWindowLayout.setupMaxFittedHeight)
    // A window of any height from the minimum scrolls the steps; below it, the minimum.
    #expect(expandedGuide.sizeThatFits(in: CGSize(width: 50, height: 50))
        == CGSize(width: HostWindowLayout.setupWidth, height: HostWindowLayout.setupMinHeight))
    #expect(expandedGuide.sizeThatFits(in: CGSize(width: 900, height: 300))
        == CGSize(width: HostWindowLayout.setupWidth, height: 300))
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
