// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HangStudio",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "HangStudio",
            path: "Sources/HangStudio"
        )
    ]
)
