import simd
import StudioCore

/// Where the preview looks from. The camera looks down its -Z axis with +Y up (the convention of
/// MetalSplatter's view matrix); orbit, pan and zoom move it around a pivot straight ahead.
/// Coordinates are COLMAP's world frame, which Brush keeps for the splats.
public struct PreviewCamera: Equatable, Sendable {
    /// Camera-to-world rotation.
    public var orientation: simd_quatf
    public var position: SIMD3<Float>
    /// Distance from the camera to the point it orbits around.
    public var pivotDistance: Float
    /// Vertical field of view in radians.
    public var fovY: Float

    public init(orientation: simd_quatf, position: SIMD3<Float>, pivotDistance: Float, fovY: Float) {
        self.orientation = orientation
        self.position = position
        self.pivotDistance = pivotDistance
        self.fovY = fovY
    }

    /// The view of an SfM image. The principal point is taken as centered, as in the undistorted
    /// dataset, so a view with the image's aspect ratio shows exactly what the image shows.
    public init(image: ColmapModel.Image, camera: ColmapModel.Camera, pivotDistance: Float) {
        let pose = Self.pose(of: image)
        // COLMAP cameras look down +Z with +Y down: turn them by 180° around X.
        let rotation = pose.cameraToWorld * simd_quatd(angle: .pi, axis: [1, 0, 0])
        orientation = simd_quatf(real: Float(rotation.real), imag: SIMD3<Float>(rotation.imag)).normalized
        position = SIMD3<Float>(pose.center)
        self.pivotDistance = pivotDistance
        fovY = Float(2 * atan(Double(camera.height) / (2 * Self.focalY(camera))))
    }

    /// Starts at the first image by name, orbiting around the median depth of the points in front of
    /// it. Nil when the model has no image.
    public static func framing(_ model: ColmapModel) -> PreviewCamera? {
        guard let image = model.images.min(by: { $0.name < $1.name }),
              let camera = model.cameras.first(where: { $0.id == image.cameraID })
        else { return nil }
        let pose = pose(of: image)
        let worldToCamera = pose.cameraToWorld.inverse
        let depths = model.points.map { worldToCamera.act($0.position - pose.center).z }.filter { $0 > 0 }.sorted()
        let depth = depths.isEmpty ? 1 : depths[depths.count / 2]
        return PreviewCamera(image: image, camera: camera, pivotDistance: Float(depth))
    }

    /// The scene's up direction: the mean of the cameras' up (-Y in COLMAP's camera frame).
    /// People hold the phone or fly the drone upright, so it is close to the true vertical.
    public static func sceneUp(_ model: ColmapModel) -> SIMD3<Float> {
        let sum = model.images.reduce(SIMD3<Double>.zero) { $0 + pose(of: $1).cameraToWorld.act([0, -1, 0]) }
        return simd_length(sum) > 0 ? SIMD3<Float>(simd_normalize(sum)) : [0, -1, 0]
    }

    public var pivot: SIMD3<Float> { position + forward * pivotDistance }
    var forward: SIMD3<Float> { orientation.act([0, 0, -1]) }

    /// World-to-camera.
    public var viewMatrix: simd_float4x4 {
        let rotation = simd_float4x4(orientation.inverse)
        var translation = matrix_identity_float4x4
        translation.columns.3 = SIMD4<Float>(-position, 1)
        return rotation * translation
    }

    /// Right-handed perspective onto Metal's depth range 0-1, with near and far planes scaled to
    /// the pivot distance.
    public func projectionMatrix(aspect: Float) -> simd_float4x4 {
        let near = pivotDistance * 0.01
        let far = pivotDistance * 1000
        let ys = 1 / tan(fovY / 2)
        let zs = far / (near - far)
        return simd_float4x4(columns: (
            [ys / aspect, 0, 0, 0], [0, ys, 0, 0], [0, 0, zs, -1], [0, 0, zs * near, 0]))
    }

    /// Turns around the pivot: `yaw` radians around `up`, then `pitch` radians around the camera's
    /// right axis.
    public mutating func orbit(yaw: Float, pitch: Float, up: SIMD3<Float>) {
        let pivot = self.pivot
        let rotation = simd_quatf(angle: yaw, axis: simd_normalize(up))
            * simd_quatf(angle: pitch, axis: orientation.act([1, 0, 0]))
        orientation = (rotation * orientation).normalized
        position = pivot + rotation.act(position - pivot)
    }

    /// Moves camera and pivot sideways, by fractions of the pivot distance.
    public mutating func pan(right: Float, up: Float) {
        position += (orientation.act([1, 0, 0]) * right + orientation.act([0, 1, 0]) * up) * pivotDistance
    }

    /// Moves toward the pivot (`factor` below 1) or away from it.
    public mutating func zoom(by factor: Float) {
        let pivot = self.pivot
        pivotDistance *= factor
        position = pivot - forward * pivotDistance
    }

    /// Center and camera-to-world rotation (COLMAP camera axes) of an image.
    private static func pose(of image: ColmapModel.Image) -> (center: SIMD3<Double>, cameraToWorld: simd_quatd) {
        let worldToCamera = simd_quatd(real: image.rotation.x, imag: [image.rotation.y, image.rotation.z, image.rotation.w])
        return (-worldToCamera.inverse.act(image.translation), worldToCamera.inverse)
    }

    /// Vertical focal length in pixels: the second parameter of models with separate fx and fy,
    /// the first of models with one focal length (COLMAP's `models.h`).
    static func focalY(_ camera: ColmapModel.Camera) -> Double {
        switch camera.model {
        case .pinhole, .openCV, .openCVFisheye, .fullOpenCV, .fov, .thinPrismFisheye, .radTanThinPrismFisheye, .fisheye,
             .division, .eucm:
            camera.parameters[1]
        default:
            camera.parameters[0]
        }
    }
}
