// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EmbeddedTailscaleSupport",
    platforms: [.iOS(.v14), .macOS(.v11), .tvOS(.v14)],
    products: [
        .library(name: "EmbeddedTailscaleSupport", targets: ["EmbeddedTailscaleSupport"])
    ],
    targets: [
        .target(name: "EmbeddedTailscaleSupport"),
        .testTarget(
            name: "EmbeddedTailscaleSupportTests",
            dependencies: ["EmbeddedTailscaleSupport"]
        )
    ]
)
