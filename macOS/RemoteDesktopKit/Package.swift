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
    targets: [
        .target(name: "RemoteCore"),
        .target(name: "HostCore", dependencies: ["RemoteCore"]),
        .target(name: "ControllerCore", dependencies: ["RemoteCore"]),
        .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"]),
        .testTarget(name: "HostCoreTests", dependencies: ["HostCore", "RemoteCore"]),
        .testTarget(name: "ControllerCoreTests", dependencies: ["ControllerCore", "RemoteCore"]),
    ]
)
