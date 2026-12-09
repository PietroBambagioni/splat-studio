// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SuperSplatHost",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SuperSplatHost")
    ]
)
