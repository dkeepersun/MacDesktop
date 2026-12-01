// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "RemoteDesktopKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RemoteCore", targets: ["RemoteCore"]),
        .library(name: "HostCore", targets: ["HostCore"]),
        .library(name: "ControllerCore", targets: ["ControllerCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "158.0.0"),
    ],
    targets: [
        .target(name: "RemoteCore", dependencies: [.product(name: "WebRTC", package: "WebRTC")]),
        .target(name: "HostCore", dependencies: ["RemoteCore"]),
        .target(name: "ControllerCore", dependencies: ["RemoteCore"]),
        // In-memory UserDefaults for the tests, and the sweep of the plists earlier tests left behind (DKS-562).
        .target(name: "TestSupport", path: "Tests/TestSupport"),
        .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore", "TestSupport"]),
        .testTarget(name: "HostCoreTests", dependencies: ["HostCore", "RemoteCore", "TestSupport"]),
        .testTarget(name: "HostUITests"),
        .executableTarget(name: "SessionWindowAppKitTest",
                          dependencies: ["ControllerCore", "RemoteCore", "TestSupport"],
                          path: "Tests/SessionWindowAppKitTest"),
        .testTarget(name: "ControllerCoreTests",
                    dependencies: ["ControllerCore", "HostCore", "RemoteCore", "SessionWindowAppKitTest",
                                   "TestSupport"]),
        // The input echo benchmark (DKS-256) runs in its own test process: in ControllerCoreTests the other
        // @MainActor tests hold the main actor long enough to fail it on a loaded machine (DKS-486).
        .testTarget(name: "InputLatencyTests",
                    dependencies: ["ControllerCore", "HostCore", "RemoteCore", .product(name: "WebRTC", package: "WebRTC")]),
        // Renders the main windows of both apps off screen into .build/ui-snapshots (DKS-516). Its own process,
        // since it turns on the accessibility tree that it reads the text frames from.
        .testTarget(name: "UISnapshotTests",
                    dependencies: ["ControllerCore", "HostCore", "RemoteCore", "TestSupport",
                                   .product(name: "WebRTC", package: "WebRTC")]),
    ]
)
