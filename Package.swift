// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MultipassDesktopPoC",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MultipassDesktopPoC",
            path: "Sources/MultipassDesktopPoC"
        )
    ]
)
