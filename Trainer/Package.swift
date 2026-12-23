// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Trainer",
    platforms: [.macOS("26.0")],
    targets: [
        // The source of the kernels goes into the program, a single file in the app, and is compiled when it starts.
        .target(
            name: "InstantGS", resources: [.embedInCode("Kernels.metal")],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "igs", dependencies: ["InstantGS"]),
        .testTarget(name: "InstantGSTests", dependencies: ["InstantGS"], resources: [.copy("quality_truck.json")]),
    ]
)
