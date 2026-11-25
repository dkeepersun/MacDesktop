import SwiftUI

@main
struct ControllerApp: App {
    var body: some Scene {
        Window("控制端", id: "controller") {
            Text("未连接")
                .frame(minWidth: 360, minHeight: 240)
        }
    }
}
