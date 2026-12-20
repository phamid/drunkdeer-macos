// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DrunkDeerMac",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DrunkDeerMac",
            path: "Sources/DrunkDeerMac"
        )
    ]
)
