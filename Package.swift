// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DigiaMediaCache",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "DigiaMediaCache", targets: ["DigiaMediaCache"]),
        .library(name: "DigiaVideoEngine", targets: ["DigiaVideoEngine"]),
    ],
    targets: [
        .target(name: "DigiaMediaCache", path: "Sources/DigiaMediaCache"),
        .target(name: "DigiaVideoEngine", dependencies: ["DigiaMediaCache"], path: "Sources/DigiaVideoEngine"),
        .testTarget(
            name: "DigiaMediaCacheTests",
            dependencies: ["DigiaMediaCache"],
            path: "Tests/DigiaMediaCacheTests"
        ),
        .testTarget(
            name: "DigiaVideoEngineTests",
            dependencies: ["DigiaVideoEngine", "DigiaMediaCache"],
            path: "Tests/DigiaVideoEngineTests",
            resources: [.copy("Resources/hls")]
        ),
    ]
)
