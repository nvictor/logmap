// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LogmapCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "LogmapCore", targets: ["LogmapCore"])],
    targets: [
        .target(name: "LogmapCore"),
        .testTarget(name: "LogmapCoreTests", dependencies: ["LogmapCore"]),
    ],
    swiftLanguageModes: [.v5]
)
