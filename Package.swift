// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Hangar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Hangar", path: "Sources/Hangar")
    ]
)
