// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MediaKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "MediaKit", targets: ["MediaKit"])
    ],
    targets: [
        .target(
            name: "MediaKit",
            path: "Sources/MediaKit"
        ),
        .testTarget(
            name: "MediaKitTests",
            dependencies: ["MediaKit"],
            path: "Tests/MediaKitTests"
        )
    ]
)
