// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "LinkPlayer",
    platforms: [.macOS("15.0")],
    dependencies: [.package(path: "../../../ios/Packages/MediaKit")],
    targets: [
        .executableTarget(name: "LinkPlayer", dependencies: ["MediaKit"]),
        .testTarget(name: "PlayerTests", dependencies: ["LinkPlayer"])
    ]
)
