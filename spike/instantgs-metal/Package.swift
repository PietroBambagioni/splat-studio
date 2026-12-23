// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "instantgs-metal",
    platforms: [.macOS("26.0")],
    targets: [
        // The kernels are compiled when the program starts, so that a change needs no build.
        .target(
            name: "InstantGS", resources: [.copy("Kernels.metal")],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "igs", dependencies: ["InstantGS"]),
        .testTarget(name: "InstantGSTests", dependencies: ["InstantGS"], resources: [.copy("quality_truck.json")]),
    ]
)
