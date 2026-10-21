// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Citrus",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Citrus",
            path: "Sources/Citrus",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
