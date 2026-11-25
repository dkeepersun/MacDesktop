import AppKit
import SwiftUI

@main
struct HostApp: App {
    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            Button("退出主机") {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
