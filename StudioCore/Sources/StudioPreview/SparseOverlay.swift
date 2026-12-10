import simd
import StudioCore

/// The sparse model drawn over the splats: points in their colors, and each SfM camera as the
/// outline of its viewing pyramid.
struct SparseOverlay {
    /// Layout of `OverlayVertex` in `Overlay.metal`: a packed float3 and four bytes, 16 bytes.
    struct Vertex: Equatable {
        var x, y, z: Float
        var color: SIMD4<UInt8>
        var position: SIMD3<Float> { [x, y, z] }

        init(_ position: SIMD3<Float>, color: SIMD4<UInt8>) {
            (x, y, z) = (position.x, position.y, position.z)
            self.color = color
        }
    }

    static let cameraColor: SIMD4<UInt8> = [255, 150, 30, 255]

    var points: [Vertex]
    /// Pairs of vertices.
    var lines: [Vertex]

    init(model: ColmapModel) {
        points = model.points.map { Vertex(SIMD3<Float>($0.position), color: SIMD4($0.color, 255)) }
        let depth = Float(Self.frustumDepth(model))
        lines = model.images.flatMap { image -> [Vertex] in
            guard let camera = model.cameras.first(where: { $0.id == image.cameraID }) else { return [] }
            return Self.frustum(image: image, camera: camera, depth: depth)
        }
    }

    /// Eight edges: center to each corner of the image at `depth` in front of it, and the four
    /// sides of that rectangle. The principal point is taken as centered, as in the undistorted
    /// dataset.
    private static func frustum(image: ColmapModel.Image, camera: ColmapModel.Camera, depth: Float) -> [Vertex] {
        let view = PreviewCamera(image: image, camera: camera, pivotDistance: 1)
        let halfWidth = depth * Float(Double(camera.width) / (2 * camera.parameters[0]))
        let halfHeight = depth * Float(Double(camera.height) / (2 * PreviewCamera.focalY(camera)))
        let corners = [SIMD3<Float>(-halfWidth, halfHeight, -depth), [halfWidth, halfHeight, -depth],
                       [halfWidth, -halfHeight, -depth], [-halfWidth, -halfHeight, -depth]]
            .map { Vertex(view.position + view.orientation.act($0), color: cameraColor) }
        let center = Vertex(view.position, color: cameraColor)
        return corners.flatMap { [center, $0] } + corners.indices.flatMap { [corners[$0], corners[($0 + 1) % 4]] }
    }

    /// A twentieth of the median distance from the cameras to the median point: small next to
    /// the scene, whatever its scale.
    private static func frustumDepth(_ model: ColmapModel) -> Double {
        guard !model.points.isEmpty, !model.images.isEmpty else { return 0.1 }
        let median = (0..<3).map { axis in
            let values = model.points.map { $0.position[axis] }.sorted()
            return values[values.count / 2]
        }
        let middle = SIMD3<Double>(median[0], median[1], median[2])
        let distances = model.images.map { simd_distance(PreviewCamera.pose(of: $0).center, middle) }.sorted()
        return max(distances[distances.count / 2] / 20, 1e-3)
    }
}
