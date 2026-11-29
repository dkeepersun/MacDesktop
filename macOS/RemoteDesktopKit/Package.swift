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
        .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"]),
        .testTarget(name: "HostCoreTests", dependencies: ["HostCore", "RemoteCore"]),
        .testTarget(name: "HostUITests"),
        .executableTarget(name: "SessionWindowAppKitTest", dependencies: ["ControllerCore", "RemoteCore"],
                          path: "Tests/SessionWindowAppKitTest"),
        .testTarget(name: "ControllerCoreTests",
                    dependencies: ["ControllerCore", "HostCore", "RemoteCore", "SessionWindowAppKitTest"]),
    ]
)
