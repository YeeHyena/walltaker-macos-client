// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Walltaker",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Walltaker", path: "Sources")
    ]
)
