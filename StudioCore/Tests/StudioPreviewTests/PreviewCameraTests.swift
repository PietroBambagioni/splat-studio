import Foundation
import simd
@testable import StudioCore
import Testing
@testable import StudioPreview

/// A PINHOLE camera with the principal point at the center, as `UndistortStep` writes them.
let testCamera = ColmapModel.Camera(id: 1, model: .pinhole, width: 640, height: 480, parameters: [500, 500, 320, 240])

/// An image looking at the origin from (2, -1, -6), rolled a little.
let testImage: ColmapModel.Image = {
    let rotation = simd_quatd(angle: 0.3, axis: simd_normalize(SIMD3<Double>(0.2, 1, 0.1)))
        * simd_quatd(angle: 0.1, axis: [0, 0, 1])
    let center = SIMD3<Double>(2, -1, -6)
    let translation = -rotation.act(center)
    return ColmapModel.Image(
        id: 1, rotation: [rotation.real, rotation.imag.x, rotation.imag.y, rotation.imag.z], translation: translation,
        cameraID: 1, name: "a.jpg", keypointCount: 0, observationCount: 0)
}()

/// Pixel of `point` in `image` with COLMAP's pinhole model.
func colmapPixel(_ point: SIMD3<Double>, image: ColmapModel.Image, camera: ColmapModel.Camera) -> SIMD2<Double> {
    let rotation = simd_quatd(real: image.rotation.x, imag: [image.rotation.y, image.rotation.z, image.rotation.w])
    let local = rotation.act(point) + image.translation
    let p = camera.parameters
    return [p[0] * local.x / local.z + p[2], p[1] * local.y / local.z + p[3]]
}

/// Pixel of `point` through the preview's matrices, for a view of `size` pixels.
func previewPixel(_ point: SIMD3<Double>, camera: PreviewCamera, size: SIMD2<Double>) -> SIMD2<Double> {
    let clip = camera.projectionMatrix(aspect: Float(size.x / size.y)) * camera.viewMatrix
        * SIMD4<Float>(SIMD3<Float>(point), 1)
    let ndc = SIMD2<Double>(Double(clip.x / clip.w), Double(clip.y / clip.w))
    return [(ndc.x + 1) / 2 * size.x, (1 - ndc.y) / 2 * size.y]
}

struct PreviewCameraTests {
    @Test func theViewOfAnSfMImageReprojectsLikeCOLMAP() throws {
        let camera = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 5)
        for point in [SIMD3<Double>(0, 0, 0), [0.5, -0.3, 1], [-1, 0.8, -0.5]] {
            let expected = colmapPixel(point, image: testImage, camera: testCamera)
            let actual = previewPixel(point, camera: camera, size: [640, 480])
            #expect(simd_distance(expected, actual) < 0.01, "\(point): \(expected) vs \(actual)")
        }
    }

    @Test func orbitingKeepsThePivotAndItsDistance() throws {
        var camera = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 5)
        let pivot = camera.pivot
        camera.orbit(yaw: 0.7, pitch: -0.4, up: [0, -1, 0])
        #expect(simd_distance(camera.pivot, pivot) < 1e-4)
        #expect(abs(simd_distance(camera.position, pivot) - 5) < 1e-4)
        // The pivot stays in the middle of the view.
        let center = previewPixel(SIMD3<Double>(pivot), camera: camera, size: [640, 480])
        #expect(simd_distance(center, [320, 240]) < 0.01)
    }

    @Test func zoomingMovesTowardThePivot() throws {
        var camera = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 5)
        let pivot = camera.pivot
        camera.zoom(by: 0.5)
        #expect(simd_distance(camera.pivot, pivot) < 1e-4)
        #expect(abs(camera.pivotDistance - 2.5) < 1e-5)
        #expect(abs(simd_distance(camera.position, pivot) - 2.5) < 1e-4)
    }

    @Test func panningMovesCameraAndPivotTogether() throws {
        var camera = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 5)
        let before = camera
        camera.pan(right: 0.1, up: -0.2)
        // A point at the pivot moves on screen; the pivot moved with the camera.
        #expect(simd_distance(camera.pivot - before.pivot, camera.position - before.position) < 1e-5)
        #expect(simd_distance(camera.position, before.position) > 0)
        #expect(camera.orientation == before.orientation)
    }

    @Test func framingStartsFromTheFirstImageAndOrbitsAroundTheMedianDepth() throws {
        var later = testImage
        later.name = "b.jpg"
        later.translation += [10, 0, 0]
        // Points 4, 6 and 8 units in front of the first image, one behind it.
        let rotation = simd_quatd(real: testImage.rotation.x, imag: [testImage.rotation.y, testImage.rotation.z, testImage.rotation.w])
        let points = [4.0, 6, 8, -3].map { depth in
            ColmapModel.Point(
                position: rotation.inverse.act(SIMD3<Double>(0, 0, depth) - testImage.translation),
                color: [255, 255, 255], error: 0, trackLength: 2)
        }
        let model = ColmapModel(cameras: [testCamera], images: [later, testImage], points: points)

        let camera = try #require(PreviewCamera.framing(model))

        let first = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 1)
        #expect(simd_distance(camera.position, first.position) < 1e-4)
        #expect(abs(camera.pivotDistance - 6) < 1e-4)
    }

    @Test func theSceneUpIsTheMeanOfTheCamerasUp() throws {
        // COLMAP cameras have +Y down: an unrotated camera's up is -Y in the world.
        var level = testImage
        level.rotation = [1, 0, 0, 0]
        let model = ColmapModel(cameras: [testCamera], images: [level, level], points: [])
        #expect(simd_distance(PreviewCamera.sceneUp(model), [0, -1, 0]) < 1e-6)
    }
}
