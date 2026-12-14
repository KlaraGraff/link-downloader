// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PanKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "PanKit", targets: ["PanKit"])
    ],
    targets: [
        .target(
            name: "PanKit",
            path: "Sources/PanKit"
        ),
        .testTarget(
            name: "PanKitTests",
            dependencies: ["PanKit"],
            path: "Tests/PanKitTests"
        )
    ]
)
