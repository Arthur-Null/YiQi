// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "YiQiCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "YiQiCore", type: .static, targets: ["YiQiCore"])],
    targets: [
        .target(name: "YiQiCore"),
        .testTarget(name: "YiQiCoreTests", dependencies: ["YiQiCore"]),
    ]
)
