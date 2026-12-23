// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PRReviewBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "PRReviewBar"),
        .testTarget(name: "PRReviewBarTests", dependencies: ["PRReviewBar"]),
    ]
)
