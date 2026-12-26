// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "noodleladle",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        .library(name: "NoodleLadle", targets: ["NoodleLadle"]),
    ],
    targets: [
        .target(name: "NoodleLadle"),
        .testTarget(name: "NoodleLadleTests", dependencies: ["NoodleLadle"]),
    ],
    swiftLanguageModes: [.v6]
)
