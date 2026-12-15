// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "xzstats",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "xzstats",
            swiftSettings: [.unsafeFlags(["-Osize"])]
        )
    ]
)
