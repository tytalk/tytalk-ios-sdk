// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TytalkSDK",
    platforms: [
        .iOS(.v13),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "TytalkSDK",
            targets: ["TytalkSDK"]
        ),
    ],
    targets: [
        .target(
            name: "TytalkSDK",
            path: "Sources/TytalkSDK"
        ),
        .executableTarget(
            name: "TytalkSDKSmoke",
            dependencies: ["TytalkSDK"],
            path: "Sources/TytalkSDKSmoke"
        ),
        .testTarget(
            name: "TytalkSDKTests",
            dependencies: ["TytalkSDK"],
            path: "Tests/TytalkSDKTests"
        ),
    ]
)
