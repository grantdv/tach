// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "tach",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "tach", path: "Sources/tach")
    ]
)
