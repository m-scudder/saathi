// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RecorderCore",
    platforms: [.iOS(.v17), .watchOS(.v10), .macOS(.v14)],
    products: [
        .library(name: "RecorderCore", targets: ["RecorderCore"]),
    ],
    targets: [
        .target(name: "RecorderCore"),
        .testTarget(name: "RecorderCoreTests", dependencies: ["RecorderCore"]),
    ]
)
