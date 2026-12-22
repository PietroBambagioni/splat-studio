// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "StudioCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "StudioCore", targets: ["StudioCore"]),
        .library(name: "StudioPreview", targets: ["StudioPreview"]),
        .library(name: "StudioEditor", targets: ["StudioEditor"]),
    ],
    dependencies: [
        // Past the 1.0.1 tag, which rejects PLYs with SH degree 1 or 2 (see DECISIONS.md).
        .package(url: "https://github.com/scier/MetalSplatter.git", revision: "464eb37c55d90d7362a79120fdf8b50d4ae03296"),
    ],
    targets: [
        // Optimized in Debug builds too: the app is run from them, and unoptimized the refinement of
        // `GeometricVerifier` takes minutes instead of seconds. Remove the flag to step through this target.
        .target(name: "StudioCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .target(
            name: "StudioPreview",
            dependencies: [
                "StudioCore",
                .product(name: "MetalSplatter", package: "MetalSplatter"),
                .product(name: "SplatIO", package: "MetalSplatter"),
            ]),
        .target(name: "StudioEditor"),
        .testTarget(name: "StudioCoreTests", dependencies: ["StudioCore"]),
        .testTarget(name: "StudioPreviewTests", dependencies: ["StudioPreview", "StudioCore"], exclude: ["Golden"]),
        .testTarget(name: "StudioEditorTests", dependencies: ["StudioEditor"]),
    ]
)
