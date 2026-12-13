// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DigiaVideoEngine",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "DigiaVideoEngine", targets: ["DigiaVideoEngine"]),
    ],
    targets: [
        .target(
            name: "DigiaVideoEngine",
            path: "Sources/DigiaVideoEngine",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "DigiaVideoEngineTests",
            dependencies: ["DigiaVideoEngine"],
            path: "Tests/DigiaVideoEngineTests",
            resources: [.copy("Resources/hls"), .copy("Resources/media")]
        ),
    ]
)
