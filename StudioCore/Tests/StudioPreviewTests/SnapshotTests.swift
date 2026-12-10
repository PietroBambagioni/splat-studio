import Foundation
import Metal
import Testing
@testable import StudioPreview

struct SnapshotTests {
    @Test(arguments: [0, 1, 2, 3])
    func loadsBrushPLYsOfEveryShDegree(shDegree: Int) async throws {
        // MetalSplatter 1.0.1 rejected degrees 1 and 2: the reason for the pinned commit.
        let device = try #require(MTLCreateSystemDefaultDevice())
        let url = FileManager.default.temporaryDirectory.appending(path: "snapshot-\(UUID().uuidString).ply")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSplatPLY([TestSplat(position: [0, 0, 0]), TestSplat(position: [1, 2, 3])], shDegree: shDegree, to: url)

        let chunk = try await Snapshot.load(url, device: device)

        #expect(chunk.splatCount == 2)
        #expect(Int(chunk.shDegree.rawValue) == shDegree)
    }
}
