// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MirrorHowlKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "MirrorHowlKit", targets: ["MirrorHowlKit"]),
    ],
    targets: [
        .target(name: "MirrorHowlKit"),
        .testTarget(name: "MirrorHowlKitTests", dependencies: ["MirrorHowlKit"]),
    ]
)
