// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DropBridge",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BridgeCore"),
        .executableTarget(name: "DropBridgeMac", dependencies: ["BridgeCore"]),
        .testTarget(name: "BridgeTests", dependencies: ["BridgeCore", "DropBridgeMac"])
    ]
)
