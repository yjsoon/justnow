// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CaptureRules",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CaptureRules", targets: ["CaptureRules"])],
    targets: [
        .target(name: "CaptureRules"),
        .testTarget(name: "CaptureRulesTests", dependencies: ["CaptureRules"])
    ]
)
