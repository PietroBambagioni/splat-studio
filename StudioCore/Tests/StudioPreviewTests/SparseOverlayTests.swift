import Foundation
import simd
@testable import StudioCore
import Testing
@testable import StudioPreview

struct SparseOverlayTests {
    @Test func pointsKeepTheirPositionAndColor() {
        let point = ColmapModel.Point(position: [1, 2, 3], color: [10, 20, 30], error: 0.5, trackLength: 3)
        let overlay = SparseOverlay(model: ColmapModel(cameras: [], images: [], points: [point]))
        #expect(overlay.points.count == 1)
        #expect(overlay.points[0].position == [1, 2, 3])
        #expect(overlay.points[0].color == [10, 20, 30, 255])
        #expect(overlay.lines.isEmpty)
        #expect(MemoryLayout<SparseOverlay.Vertex>.stride == 16)
    }

    @Test func eachCameraIsAFrustumWhoseBaseCoversItsImage() throws {
        let points = [SIMD3<Double>(0, 0, 0), [4, 0, 0]].map {
            ColmapModel.Point(position: $0, color: [0, 0, 0], error: 0, trackLength: 2)
        }
        let model = ColmapModel(cameras: [testCamera], images: [testImage], points: points)
        let overlay = SparseOverlay(model: model)

        // Four edges from the center and four around the base, as pairs of vertices.
        #expect(overlay.lines.count == 16)
        let center = PreviewCamera(image: testImage, camera: testCamera, pivotDistance: 1).position
        let apexes = stride(from: 0, to: 8, by: 2).map { overlay.lines[$0].position }
        #expect(apexes.allSatisfy { simd_distance($0, center) < 1e-4 })
        let corners = Set(overlay.lines.map(\.position).filter { simd_distance($0, center) > 1e-4 }.map {
            colmapPixel(SIMD3<Double>($0), image: testImage, camera: testCamera)
        }.map { SIMD2<Int>(Int(($0.x).rounded()), Int(($0.y).rounded())) })
        #expect(corners == [[0, 0], [640, 0], [640, 480], [0, 480]])
    }
}
