// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DigiaMediaCache",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "DigiaMediaCache", targets: ["DigiaMediaCache"]),
    ],
    targets: [
        .target(name: "DigiaMediaCache", path: "Sources/DigiaMediaCache"),
        .testTarget(
            name: "DigiaMediaCacheTests",
            dependencies: ["DigiaMediaCache"],
            path: "Tests/DigiaMediaCacheTests"
        ),
    ]
)
