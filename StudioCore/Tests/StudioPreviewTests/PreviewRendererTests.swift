import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
@testable import StudioCore
import Testing
import UniformTypeIdentifiers
@testable import StudioPreview

/// Renders are compared with PNGs in `Golden/`. To record them again after an intended change, run
/// the tests with `STUDIOCORE_RECORD_GOLDEN=1` and look at the new images before committing them.
@MainActor
struct PreviewRendererTests {
    static let size = 128
    let device = MTLCreateSystemDefaultDevice()!

    /// Four splats, two round and one stretched and turned, around the origin.
    static let splats = [
        TestSplat(position: [-0.8, 0, 0], color: [0.9, 0.1, 0.1], logScale: [-2, -2, -2]),
        TestSplat(position: [0.8, 0, 0], color: [0.1, 0.9, 0.1], logScale: [-2, -2, -2]),
        TestSplat(position: [0, 0.8, 0], color: [0.1, 0.2, 0.9], logScale: [-2, -2, -2]),
        TestSplat(position: [0, -0.8, 0], color: [0.9, 0.9, 0.9], logScale: [-1.6, -3, -3],
                  rotation: [cos(Float.pi / 12), 0, 0, sin(Float.pi / 12)]),
    ]

    /// Three points and one camera at (0.6, 0.6, 2.5) looking down -Z.
    static let model = ColmapModel(
        cameras: [ColmapModel.Camera(id: 1, model: .pinhole, width: 640, height: 480, parameters: [500, 500, 320, 240])],
        images: [ColmapModel.Image(id: 1, rotation: [0, 1, 0, 0], translation: [-0.6, 0.6, 2.5], cameraID: 1,
                                   name: "a.jpg", keypointCount: 0, observationCount: 0)],
        points: [
            ColmapModel.Point(position: [0, 0, 0], color: [255, 220, 0], error: 0, trackLength: 2),
            ColmapModel.Point(position: [-0.8, 0.8, 0], color: [0, 220, 255], error: 0, trackLength: 2),
            ColmapModel.Point(position: [0.8, -0.8, 0], color: [255, 0, 255], error: 0, trackLength: 2),
        ])

    static let camera = PreviewCamera(orientation: simd_quatf(angle: 0, axis: [0, 1, 0]), position: [0, 0, 4],
                                      pivotDistance: 4, fovY: 0.9)

    @Test func splatsWithPointsAndCameras() async throws {
        let renderer = try await makeRenderer()
        renderer.showSparseModel(Self.model)
        try compare(render(renderer), golden: "splats-points-cameras")
    }

    @Test func splatsAlone() async throws {
        let renderer = try await makeRenderer()
        renderer.showSparseModel(Self.model)
        renderer.showsPoints = false
        renderer.showsCameras = false
        try compare(render(renderer), golden: "splats")
    }

    @Test func overlayWithoutSnapshot() throws {
        let renderer = try PreviewRenderer(device: device)
        renderer.showSparseModel(Self.model)
        try compare(render(renderer), golden: "points-cameras")
    }

    /// The second snapshot replaces the first: only its splats are drawn.
    @Test func aNewSnapshotReplacesTheOld() async throws {
        let renderer = try await makeRenderer()
        let url = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).ply")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSplatPLY(Array(Self.splats.prefix(2)), shDegree: 0, to: url)
        await renderer.showSnapshot(try await Snapshot.load(url, device: device))
        try compare(render(renderer), golden: "two-splats")
    }

    @Test func removingTheSnapshotLeavesTheOverlay() async throws {
        let renderer = try await makeRenderer()
        renderer.showSparseModel(Self.model)
        await renderer.removeSnapshot()
        try compare(render(renderer), golden: "points-cameras")
    }

    private func makeRenderer() async throws -> PreviewRenderer {
        let renderer = try PreviewRenderer(device: device)
        let url = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID().uuidString).ply")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSplatPLY(Self.splats, shDegree: 0, to: url)
        await renderer.showSnapshot(try await Snapshot.load(url, device: device))
        return renderer
    }

    /// RGBA bytes, row by row from the top.
    private func render(_ renderer: PreviewRenderer) throws -> [UInt8] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: PreviewRenderer.colorFormat, width: Self.size, height: Self.size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let commandBuffer = try #require(device.makeCommandQueue()?.makeCommandBuffer())
        #expect(try renderer.encode(camera: Self.camera, to: texture, commandBuffer: commandBuffer))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        var pixels = [UInt8](repeating: 0, count: Self.size * Self.size * 4)
        texture.getBytes(&pixels, bytesPerRow: Self.size * 4, from: MTLRegionMake2D(0, 0, Self.size, Self.size), mipmapLevel: 0)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            pixels.swapAt(offset, offset + 2)  // BGRA to RGBA
        }
        return pixels
    }

    /// Fails when more than 0.1% of the pixels (16) differ by more than 8 levels in a channel, and
    /// leaves the render in the temporary directory to look at.
    private func compare(_ pixels: [UInt8], golden name: String) throws {
        let golden = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Golden/\(name).png")
        if ProcessInfo.processInfo.environment["STUDIOCORE_RECORD_GOLDEN"] == "1" {
            try writePNG(pixels, to: golden)
            Issue.record("Recorded \(golden.path)")
            return
        }
        let expected = try readPNG(golden)
        let differing = stride(from: 0, to: pixels.count, by: 4).count { offset in
            (0..<3).contains { abs(Int(pixels[offset + $0]) - Int(expected[offset + $0])) > 8 }
        }
        if differing > Self.size * Self.size / 1000 {
            let actual = FileManager.default.temporaryDirectory.appending(path: "\(name)-actual.png")
            try writePNG(pixels, to: actual)
            Issue.record("\(differing) pixels differ from \(name).png; render left at \(actual.path)")
        }
    }

    private func writePNG(_ pixels: [UInt8], to url: URL) throws {
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(
            width: Self.size, height: Self.size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Self.size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func readPNG(_ url: URL) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil), "No golden image at \(url.path)")
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: Self.size * Self.size * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: Self.size, height: Self.size, bitsPerComponent: 8, bytesPerRow: Self.size * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
            return true
        }
        try #require(drawn)
        return pixels
    }
}
