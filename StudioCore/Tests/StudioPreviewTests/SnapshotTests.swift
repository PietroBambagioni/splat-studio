import Foundation
import Metal
import Testing
@testable import StudioPreview

/// SplatIO waits forever on a PLY it cannot finish reading: a regression would hang, not fail.
@Suite(.timeLimit(.minutes(1)))
struct SnapshotTests {
    let device = MTLCreateSystemDefaultDevice()!

    @Test(arguments: [0, 1, 2, 3])
    func loadsBrushPLYsOfEveryShDegree(shDegree: Int) async throws {
        // MetalSplatter 1.0.1 rejected degrees 1 and 2: the reason for the pinned commit.
        let url = try writePLY(count: 2, shDegree: shDegree)
        defer { try? FileManager.default.removeItem(at: url) }

        let chunk = try await Snapshot.load(url, device: device)

        #expect(chunk.splatCount == 2)
        #expect(Int(chunk.shDegree.rawValue) == shDegree)
    }

    /// Brush writes snapshots in place: the live preview can find one half written.
    @Test(arguments: [1, 100, 1000])
    func aSnapshotCutShortFailsToLoad(missingBytes: Int) async throws {
        let url = try writePLY(count: 20, shDegree: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        try data.prefix(data.count - missingBytes).write(to: url)

        await #expect(throws: SnapshotError.unexpectedSize(expected: data.count, actual: data.count - missingBytes)) {
            try await Snapshot.load(url, device: self.device)
        }
    }

    @Test func aSnapshotWithTrailingBytesFailsToLoad() async throws {
        let url = try writePLY(count: 2, shDegree: 0)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        try (data + [0, 0, 0, 0]).write(to: url)

        await #expect(throws: SnapshotError.unexpectedSize(expected: data.count, actual: data.count + 4)) {
            try await Snapshot.load(url, device: self.device)
        }
    }

    @Test(arguments: ["ply\nformat ascii 1.0\nelement vertex 0\nend_header\n", "ply\nformat binary_little_endian 1.0\n"])
    func aPLYBrushDoesNotWriteFailsToLoad(text: String) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "snapshot-\(UUID().uuidString).ply")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)

        await #expect(throws: SnapshotError.self) { try await Snapshot.load(url, device: self.device) }
    }

    private func writePLY(count: Int, shDegree: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "snapshot-\(UUID().uuidString).ply")
        try writeSplatPLY((0..<count).map { TestSplat(position: [Float($0), 0, 0]) }, shDegree: shDegree, to: url)
        return url
    }
}
