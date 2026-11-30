import Foundation

/// Tests that show a window on screen, fill the screen or launch another app interrupt whoever is using
/// this Mac, so they run only when asked for: `MAC_DESKTOP_WINDOW_TESTS=1`, which
/// `scripts/verify.sh --window-tests` sets (DKS-526). Mark each such test with
/// `.enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1")`.
enum WindowTests {
    static let enabled = ProcessInfo.processInfo.environment["MAC_DESKTOP_WINDOW_TESTS"] == "1"
}
