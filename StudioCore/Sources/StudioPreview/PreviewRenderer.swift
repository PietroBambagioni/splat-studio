import Metal
import MetalSplatter
import simd
import StudioCore

/// Draws a splat snapshot and, over it, the points and cameras of the sparse model. It encodes
/// into a command buffer the caller commits: a view's drawable in the app, a texture in tests.
@MainActor
public final class PreviewRenderer {
    /// MetalSplatter writes linear color and leaves the sRGB encoding to the target.
    public static let colorFormat = MTLPixelFormat.bgra8Unorm_srgb
    /// A dark gray, in linear values.
    static let background = MTLClearColor(red: 0.02, green: 0.02, blue: 0.02, alpha: 1)

    public let device: MTLDevice
    public var showsPoints = true
    public var showsCameras = true
    /// Side of the square drawn for each point, in pixels of the target.
    public var pointSize: Float = 3

    /// Called on a background thread after each sort of the splats for the latest camera. A frame
    /// drawn before the sort caught up with the camera can show splats in the wrong order: draw again.
    public var onSortComplete: (@Sendable () -> Void)? {
        didSet {
            guard let handler = onSortComplete else { return splats.onSortComplete = nil }
            splats.onSortComplete = { @Sendable _ in handler() }
        }
    }

    private let splats: SplatRenderer
    private let overlay: MTLRenderPipelineState
    private var snapshot: ChunkID?
    private var points: (buffer: MTLBuffer, count: Int)?
    private var lines: (buffer: MTLBuffer, count: Int)?

    public init(device: MTLDevice) throws {
        self.device = device
        // No depth: the overlay is drawn over the splats, not inside them.
        splats = try SplatRenderer(device: device, colorFormat: Self.colorFormat, depthFormat: .invalid, sampleCount: 1,
                                   maxViewCount: 1, maxSimultaneousRenders: 3, clearColor: Self.background)
        let library = try device.makeLibrary(source: Self.overlayShader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "overlayVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "overlayFragment")
        descriptor.colorAttachments[0].pixelFormat = Self.colorFormat
        overlay = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Shows `chunk` in place of the current snapshot, once its splats have been sorted: the switch
    /// never draws them unsorted. Calls must not overlap.
    public func showSnapshot(_ chunk: SplatChunk) async {
        // Registered before the chunk is added, so the sort the addition starts cannot finish
        // unseen. Sorts that started before the addition are discarded by the sorter and do not
        // count; one that ends in between, while the camera moves, enables the chunk a sort early.
        let (sorted, sortFinished) = AsyncStream<Void>.makeStream()
        splats.afterNextSort { sortFinished.finish() }
        let id = await splats.addChunk(chunk, enabled: false)
        for await _ in sorted {}
        await Self.swap(in: splats, enable: id, remove: snapshot)
        snapshot = id
    }

    /// Shows no splats, only the sparse model. Calls must not overlap with `showSnapshot`.
    public func removeSnapshot() async {
        guard let snapshot else { return }
        self.snapshot = nil
        await splats.removeChunk(snapshot)
    }

    /// Enables `id` and removes `previous` with no frame drawn in between.
    @concurrent private nonisolated static func swap(in splats: SplatRenderer, enable id: ChunkID,
                                                     remove previous: ChunkID?) async {
        await splats.withChunkAccess {
            await splats.setChunkEnabled(id, enabled: true)
            if let previous { await splats.removeChunk(previous) }
        }
    }

    /// Shows the points and cameras of `model`, or none.
    public func showSparseModel(_ model: ColmapModel?) {
        let geometry = model.map(SparseOverlay.init)
        points = geometry.flatMap { makeBuffer($0.points) }
        lines = geometry.flatMap { makeBuffer($0.lines) }
    }

    /// Encodes the frame seen by `camera` into `texture`, which has `colorFormat`. Returns false
    /// when MetalSplatter skipped the splats (busy with a snapshot change, or no sort ready in
    /// 0.1 s): the frame lacks them and should not be shown.
    @discardableResult
    public func encode(camera: PreviewCamera, to texture: MTLTexture, commandBuffer: MTLCommandBuffer) throws -> Bool {
        let size = SIMD2(texture.width, texture.height)
        let projection = camera.projectionMatrix(aspect: Float(size.x) / Float(size.y))
        let viewport = MTLViewport(originX: 0, originY: 0, width: Double(size.x), height: Double(size.y), znear: 0, zfar: 1)
        let drewSplats = try snapshot != nil && splats.render(
            viewports: [.init(viewport: viewport, projectionMatrix: projection, viewMatrix: camera.viewMatrix, screenSize: size)],
            colorTexture: texture, colorStoreAction: .store, depthTexture: nil, rasterizationRateMap: nil,
            renderTargetArrayLength: 0, to: commandBuffer)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = drewSplats ? .load : .clear
        pass.colorAttachments[0].clearColor = Self.background
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var uniforms = OverlayUniforms(viewProjection: projection * camera.viewMatrix, pointSize: pointSize)
        encoder.setRenderPipelineState(overlay)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<OverlayUniforms>.stride, index: 1)
        if showsCameras, let lines {
            encoder.setVertexBuffer(lines.buffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lines.count)
        }
        if showsPoints, let points {
            encoder.setVertexBuffer(points.buffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: points.count)
        }
        encoder.endEncoding()
        return snapshot == nil || drewSplats
    }

    private func makeBuffer(_ vertices: [SparseOverlay.Vertex]) -> (buffer: MTLBuffer, count: Int)? {
        guard !vertices.isEmpty,
              let buffer = vertices.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
        else { return nil }
        return (buffer, vertices.count)
    }

    /// Layout of `OverlayUniforms` in the shader.
    private struct OverlayUniforms {
        var viewProjection: simd_float4x4
        var pointSize: Float
    }

    /// Compiled at startup: a library in the package's resources would need a bundle of its own.
    private static let overlayShader = """
        #include <metal_stdlib>
        using namespace metal;

        struct OverlayVertex {
            packed_float3 position;
            uchar4 color;
        };

        struct OverlayUniforms {
            float4x4 viewProjection;
            float pointSize;
        };

        struct OverlayFragment {
            float4 position [[position]];
            float4 color;
            float pointSize [[point_size]];
        };

        vertex OverlayFragment overlayVertex(uint id [[vertex_id]],
                                             const device OverlayVertex *vertices [[buffer(0)]],
                                             constant OverlayUniforms &uniforms [[buffer(1)]]) {
            OverlayVertex v = vertices[id];
            // COLMAP colors are sRGB; the target encodes linear values on write.
            float3 srgb = float3(v.color.rgb) / 255.0;
            float3 linear = select(pow((srgb + 0.055) / 1.055, 2.4), srgb / 12.92, srgb <= 0.04045);
            OverlayFragment out;
            out.position = uniforms.viewProjection * float4(float3(v.position), 1);
            out.color = float4(linear, float(v.color.a) / 255.0);
            out.pointSize = uniforms.pointSize;
            return out;
        }

        fragment float4 overlayFragment(OverlayFragment in [[stage_in]]) {
            return in.color;
        }
        """
}
