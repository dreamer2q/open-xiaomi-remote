// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OpenXiaomiRemote",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "OpenXiaomiRemote",
            path: "Sources/MiRemote",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
