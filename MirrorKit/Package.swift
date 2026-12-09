// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MirrorKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "MirrorKit", targets: ["MirrorKit"]),
    ],
    targets: [
        .target(name: "MirrorKit"),
        .testTarget(name: "MirrorKitTests", dependencies: ["MirrorKit"]),
    ]
)
