import Foundation
import SQLite3
import Testing
@testable import StudioCore

/// A COLMAP database with only the tables `ColmapDatabase.keypointScales()` reads: each image's
/// keypoints as `cols` float32 values per row.
private func keypointDatabase(at url: URL, images: [(id: Int64, cols: Int, values: [Float])]) throws -> ColmapDatabase {
    var handle: OpaquePointer?
    guard sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    defer { sqlite3_close(handle) }
    let schema = """
        CREATE TABLE images (image_id INTEGER PRIMARY KEY NOT NULL, name TEXT NOT NULL UNIQUE, camera_id INTEGER NOT NULL);
        CREATE TABLE keypoints (image_id INTEGER PRIMARY KEY NOT NULL, rows INTEGER NOT NULL, cols INTEGER NOT NULL, data BLOB);
        """
    guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    for image in images {
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, "INSERT INTO keypoints VALUES (?, ?, ?, ?)", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, image.id)
        sqlite3_bind_int64(statement, 2, Int64(image.cols == 0 ? 0 : image.values.count / image.cols))
        sqlite3_bind_int64(statement, 3, Int64(image.cols))
        _ = image.values.withUnsafeBytes {
            sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }
    return try ColmapDatabase(at: url)
}

/// A keypoint row as COLMAP 4.2.1 stores it: x, y and the affine shape a11, a12, a21, a22.
private func keypoint(scale: Float, angle: Float = 0.5) -> [Float] {
    [10, 20, scale * cos(angle), -scale * sin(angle), scale * sin(angle), scale * cos(angle)]
}

struct LoopPairsTests {
    @Test func keypointScalesFollowCOLMAP() throws {
        let sandbox = try Sandbox()
        // COLMAP's FeatureKeypoint::ComputeScale: the mean of the norms of the shape's columns.
        let anisotropic: [Float] = [0, 0, 3, 0, 0, 1]
        let database = try keypointDatabase(at: sandbox.folder.appending(path: "database.db"), images: [
            (id: 1, cols: 6, values: keypoint(scale: 2) + keypoint(scale: 0.5, angle: 2) + anisotropic),
            (id: 2, cols: 6, values: []),
        ])

        let scales = try database.keypointScales()

        #expect(scales.keys.sorted() == [1, 2])
        #expect(zip(try #require(scales[1]), [2, 0.5, 2] as [Float]).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(scales[2] == [])
    }

    @Test func keypointsWithoutAnAffineShapeAreRefused() throws {
        let sandbox = try Sandbox()
        let database = try keypointDatabase(
            at: sandbox.folder.appending(path: "database.db"), images: [(id: 3, cols: 4, values: [1, 2, 3, 4])])

        #expect(throws: ColmapDatabaseError.unsupportedKeypoints(imageID: 3, columns: 4)) { try database.keypointScales() }
    }

    @Test func largestScaleKeepsTheLargestFeaturesFirst() throws {
        let rows: [[UInt8]] = (0..<4).map { [UInt8($0)] + [UInt8](repeating: 0, count: 127) }
        let image = ColmapDatabase.Descriptors(imageID: 9, name: "a.jpg", values: rows.flatMap { $0 })
        let scales: [Float] = [1, 5, 3, 5]

        let two = try image.largestScale(2, scales: scales)
        let all = try image.largestScale(10, scales: scales)

        // Largest first, ties in index order; the rows keep their values.
        #expect(two.imageID == 9 && two.name == "a.jpg")
        #expect(two.values == rows[1] + rows[3])
        #expect(all.values == rows[1] + rows[3] + rows[2] + rows[0])
        #expect(throws: ColmapDatabaseError.corruptKeypoints(imageID: 9)) { try image.largestScale(2, scales: [1, 2]) }
    }

    @Test func loopPairsComeFromTheLargestScaleFeatures() throws {
        // Image 1 copies rows 0-99 of image 0, image 2 copies rows 0-99 of image 1 (so of image 0
        // too). Those rows are the 100 largest features of images 0 and 1, and the 100 smallest of
        // image 2. Full matching finds every pair, the pre-check on 100 features only the first.
        let images = syntheticDescriptors(counts: [200, 200, 200], copies: 100, seed: 11)
        let large = (0..<200).map { $0 < 100 ? Float(10 + $0) : 1 }
        let small = (0..<200).map { $0 < 100 ? Float(0.5) : 2 }
        let full = try GPUMatcher().matchExhaustive(images).map { [$0.a, $0.b] }
        #expect(full.contains([1, 2]) && full.contains([2, 3]))

        let pairs = try SfMStep.loopPairs(images, scales: [1: large, 2: large, 3: small], features: 100, minMatches: 8)

        #expect(pairs.map { [$0.0, $0.1] } == [[0, 1]])
    }

    @Test func loopPartnersJoinSequentialAndLoopPairsOnce() {
        // Sequential partners may point back when name order is not index order: 2 lists 0.
        let sequential = [[1], [], [0, 1]]
        let loops = [(0, 2), (0, 1), (1, 2), (0, 2)]

        #expect(SfMStep.joinedPartners(sequential, loops: loops) == [[1, 2], [2], []])
    }
}

/// Compares the pre-check with the pairs `spike/scripts/preemptive_recall.py --write-pairs 512 8`
/// found on the same database (PyTorch, the same rule; scales by determinant instead of COLMAP's
/// column norms, which can reorder near-equal scales at the 512th place). Reads descriptors and
/// keypoints only; the database is opened for writing, so pass a copy.
///
///     STUDIOCORE_LOOP_DATABASE=copy.db STUDIOCORE_LOOP_REFERENCE=pairs.txt \
///         swift test -c release --filter RealLoopPairsCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_LOOP_REFERENCE"] != nil))
struct RealLoopPairsCheck {
    @Test func matchesThePrototype() throws {
        let environment = ProcessInfo.processInfo.environment
        let database = try ColmapDatabase(at: URL(filePath: try #require(environment["STUDIOCORE_LOOP_DATABASE"])))
        let reference = Set(try String(contentsOfFile: try #require(environment["STUDIOCORE_LOOP_REFERENCE"]), encoding: .utf8)
            .split(whereSeparator: \.isNewline).compactMap { Int64($0) })

        let clock = ContinuousClock()
        let start = clock.now
        let images = try database.descriptors()
        let scales = try database.keypointScales()
        let read = clock.now - start
        let pairs = try SfMStep.loopPairs(images, scales: scales)
        let found = Set(pairs.map { ColmapDatabase.pairID(images[$0.0].imageID, images[$0.1].imageID) })
        let common = found.intersection(reference).count
        print("""
            loop pairs: \(images.count) images read in \(read), \(found.count) pairs in \(clock.now - start - read); \
            prototype \(reference.count), common \(common)
            """)
        #expect(Double(common) >= 0.99 * Double(reference.count))
        #expect(Double(common) >= 0.99 * Double(found.count))
    }
}
