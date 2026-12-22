import Foundation
import SQLite3
import Testing
@testable import StudioCore

/// Grey test images: Gaussian blobs, bright or dark, on a grey background.
struct Blob {
    var x: Double, y: Double, sigma: Double, amplitude: Double
}

func blobImage(width: Int, height: Int, blobs: [Blob]) -> SIFTExtractor.Image {
    var values = [Double](repeating: 128, count: width * height)
    for blob in blobs {
        let reach = Int((5 * blob.sigma).rounded(.up))
        for y in max(0, Int(blob.y) - reach)...min(height - 1, Int(blob.y) + reach) {
            for x in max(0, Int(blob.x) - reach)...min(width - 1, Int(blob.x) + reach) {
                let dx = Double(x) - blob.x, dy = Double(y) - blob.y
                values[y * width + x] += blob.amplitude * exp(-(dx * dx + dy * dy) / (2 * blob.sigma * blob.sigma))
            }
        }
    }
    return SIFTExtractor.Image(
        width: width, height: height, grey: values.map { UInt8(min(255, max(0, $0.rounded()))) })
}

/// Blobs of many sizes at random places: enough structure for hundreds of features on every octave.
func randomBlobs(width: Int, height: Int, count: Int, seed: UInt64) -> SIFTExtractor.Image {
    var generator = SeededGenerator(seed: seed)
    return blobImage(width: width, height: height, blobs: (0..<count).map { _ in
        Blob(
            x: .random(in: 0..<Double(width), using: &generator), y: .random(in: 0..<Double(height), using: &generator),
            sigma: exp(.random(in: log(1)..<log(10), using: &generator)),
            amplitude: .random(in: 25...70, using: &generator) * (Bool.random(using: &generator) ? 1 : -1))
    })
}

private func distance(_ a: SIFTExtractor.Features, _ i: Int, _ b: SIFTExtractor.Features, _ j: Int) -> Double {
    let sum = (0..<128).reduce(0) { sum, k in
        let d = Int(a.descriptors[i * 128 + k]) - Int(b.descriptors[j * 128 + k])
        return sum + d * d
    }
    return Double(sum).squareRoot()
}

func turn(_ a: Float, _ b: Float) -> Double {
    abs(remainder(Double(a - b), 2 * .pi))
}

/// The features in a COLMAP 4.2.1 database, by image name.
func colmapFeatures(at url: URL) throws -> [String: SIFTExtractor.Features] {
    var handle: OpaquePointer?, statement: OpaquePointer?
    defer { sqlite3_finalize(statement); sqlite3_close(handle) }
    let sql = """
        SELECT i.name, k.data, d.data FROM images i JOIN keypoints k USING (image_id) JOIN descriptors d USING (image_id)
        """
    // COLMAP leaves its databases in WAL mode, which SQLite cannot open read-only.
    try #require(sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
    try #require(sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK)
    func blob(_ column: Int32) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, column), count: Int(sqlite3_column_bytes(statement, column)))
    }
    var result: [String: SIFTExtractor.Features] = [:]
    while sqlite3_step(statement) == SQLITE_ROW {
        let values = blob(1)
        result[String(cString: sqlite3_column_text(statement, 0))] = .init(
            // x, y and the affine shape a11, a12, a21, a22: a rotation, with its columns times the scale.
            keypoints: stride(from: 0, to: values.count, by: 24).map { row in
                let v = (0..<6).map { values.loadUnaligned(fromByteOffset: row + 4 * $0, as: Float.self) }
                return .init(x: v[0], y: v[1], scale: (hypot(v[2], v[4]) + hypot(v[3], v[5])) / 2, orientation: atan2(v[4], v[2]))
            },
            descriptors: Array(blob(2)))
    }
    return result
}

struct SIFTExtractorTests {
    let fixture = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/sift")

    @Test(arguments: [("colmap.db", 3200), ("colmap-160.db", 160)])
    func reproducesCOLMAPOnATexture(database: String, maxImageSize: Int) async throws {
        // Made by spike/scripts/make_sift_fixture.py. Same features in the same order.
        let expected = try #require(try colmapFeatures(at: fixture.appending(path: database))["texture.jpg"])
        let features = try await SIFTExtractor(maxImageSize: maxImageSize)
            .extract(.init(contentsOf: fixture.appending(path: "texture.jpg")))

        try #require(features.keypoints.count == expected.keypoints.count)
        var farthest = 0.0, distances: [Double] = []
        for (i, (ours, theirs)) in zip(features.keypoints, expected.keypoints).enumerated() {
            farthest = max(farthest, Double(hypot(ours.x - theirs.x, ours.y - theirs.y)))
            #expect(abs(ours.scale / theirs.scale - 1) < 0.001 && turn(ours.orientation, theirs.orientation) < 0.01, "\(i)")
            distances.append(distance(features, i, expected, i))
        }
        distances.sort()
        print("sift: \(expected.keypoints.count) features, farthest \(farthest) px, descriptor distance",
              "median \(distances[distances.count / 2]), p95 \(distances[distances.count * 95 / 100]), max \(distances.last!)")
        #expect(farthest < 0.01)
        #expect(distances[distances.count * 95 / 100] < 3)
        #expect(distances.last! < 10)
    }

    @Test func findsABlobAtItsCentreAndScale() async throws {
        // COLMAP puts the centre of pixel (x, y) at (x + 0.5, y + 0.5). The scale-space response of
        // a Gaussian blob peaks near its own sigma.
        for (sigma, amplitude) in [(3.0, 80.0), (6.0, -80.0), (12.0, 80.0)] {
            let image = blobImage(width: 200, height: 160, blobs: [Blob(x: 90.3, y: 71.6, sigma: sigma, amplitude: amplitude)])
            let features = try await SIFTExtractor().extract(image)
            #expect(!features.keypoints.isEmpty, "sigma \(sigma)")
            for keypoint in features.keypoints {
                #expect(abs(keypoint.x - 90.8) < 0.15 && abs(keypoint.y - 72.1) < 0.15, "sigma \(sigma): \(keypoint)")
                #expect(abs(Double(keypoint.scale) / sigma - 1) < 0.2, "sigma \(sigma): \(keypoint)")
            }
        }
    }

    @Test func aRotatedImageGivesTheRotatedFeatures() async throws {
        // The octaves of the turned image fall on other pixels: COLMAP itself finds 97.8% again.
        let image = try SIFTExtractor.Image(contentsOf: fixture.appending(path: "texture.jpg"))
        let (width, height) = (image.width, image.height)
        // Turned by 90 degrees: pixel (x, y) goes to (height - 1 - y, x).
        var turned = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let to = (x * height + (height - 1 - y)) * 4, from = (y * width + x) * 4
                turned[to..<to + 4] = image.pixels[from..<from + 4]
            }
        }
        let extractor = try SIFTExtractor()
        let a = try await extractor.extract(image)
        let b = try await extractor.extract(.init(width: height, height: width, pixels: turned))

        let found = a.keypoints.indices.count { i in
            let k = a.keypoints[i]
            let x = Float(height) - k.y, y = k.x
            return b.keypoints.indices.contains { j in
                let other = b.keypoints[j]
                return hypot(other.x - x, other.y - y) < 0.3 && abs(other.scale / k.scale - 1) < 0.05
                    && turn(other.orientation, k.orientation + .pi / 2) < 0.1 && distance(a, i, b, j) < 60
            }
        }
        #expect(Double(found) > 0.95 * Double(a.keypoints.count), "\(found) of \(a.keypoints.count)")
    }

    @Test func unreadableFilesAreReported() throws {
        let sandbox = try Sandbox()
        let jpeg = try Data(contentsOf: fixture.appending(path: "texture.jpg"))
        for (name, data) in [("truncated.jpg", jpeg.prefix(jpeg.count / 2)), ("text.jpg", Data("not a JPEG".utf8)), ("empty.jpg", Data())] {
            let url = sandbox.folder.appending(path: name)
            try data.write(to: url)
            #expect(throws: ImagingError.unreadableImage(path: url.path(percentEncoded: false)), "\(name)") {
                try SIFTExtractor.Image(contentsOf: url)
            }
        }
        let missing = sandbox.folder.appending(path: "missing.jpg")
        #expect(throws: ImagingError.unreadableImage(path: missing.path(percentEncoded: false))) {
            try SIFTExtractor.Image(contentsOf: missing)
        }
    }

    @Test func descriptorsAreRootSIFTOfNorm512() async throws {
        let features = try await SIFTExtractor().extract(randomBlobs(width: 320, height: 240, count: 250, seed: 3))
        #expect(features.descriptors.count == features.keypoints.count * 128)
        for row in features.keypoints.indices {
            let norm = features.descriptors[row * 128..<(row + 1) * 128].reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
            #expect(abs(norm - 512) < 8)
        }
    }

    @Test func aboveTheLimitTheFinestLevelsAreDroppedWhole() async throws {
        // COLMAP counts keypoints from the coarsest level down and keeps the level that passes the
        // limit, so the result is the tail of the full one and holds at least `maxFeatures` keypoints.
        let image = randomBlobs(width: 320, height: 240, count: 250, seed: 3)
        let all = try await SIFTExtractor().extract(image)
        let limited = try await SIFTExtractor(maxFeatures: 60).extract(image)

        #expect(limited.keypoints.count < all.keypoints.count)
        #expect(Array(all.keypoints.suffix(limited.keypoints.count)) == limited.keypoints)
        #expect(Array(all.descriptors.suffix(limited.descriptors.count)) == limited.descriptors)
        #expect(Set(limited.keypoints.map { SIMD2($0.x, $0.y) }).count >= 60)
        #expect(try await SIFTExtractor(maxFeatures: all.keypoints.count).extract(image) == all)
    }

    @Test func imagesWithoutStructureHaveNoFeatures() async throws {
        let extractor = try SIFTExtractor()
        for (width, height) in [(64, 48), (5, 4), (2, 2), (1, 1), (300, 1)] {
            let features = try await extractor.extract(
                .init(width: width, height: height, grey: .init(repeating: 90, count: width * height)))
            #expect(features.keypoints.isEmpty && features.descriptors.isEmpty, "\(width)x\(height)")
        }
    }

    @Test func aBatchGivesTheFeaturesOfEachImage() async throws {
        // Sizes change within the batch, so buffers cannot be reused blindly.
        let images = (0..<9).map { randomBlobs(width: 160 + 40 * ($0 % 3), height: 120 + 30 * ($0 % 2), count: 60, seed: UInt64($0)) }
        let extractor = try SIFTExtractor()
        var expected: [Int: SIFTExtractor.Features] = [:]
        for (index, image) in images.enumerated() { expected[index] = try await extractor.extract(image) }

        var results: [Int: SIFTExtractor.Features] = [:]
        try await extractor.extract(count: images.count, load: { images[$0] }) { index, features in
            #expect(results[index] == nil)
            results[index] = features
        }

        #expect(results == expected)
    }

    @Test func aBatchStopsAtTheFirstFailedLoad() async throws {
        let image = randomBlobs(width: 160, height: 120, count: 60, seed: 1)
        let extractor = try SIFTExtractor()
        await #expect(throws: ImagingError.unreadableImage(path: "3")) {
            try await extractor.extract(count: 100, load: {
                if $0 == 3 { throw ImagingError.unreadableImage(path: "3") }
                return image
            }) { index, _ in #expect(index < 20) }
        }
    }

    @Test func aBatchStopsWhenCancelled() async throws {
        let image = randomBlobs(width: 160, height: 120, count: 60, seed: 1)
        let extractor = try SIFTExtractor()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await extractor.extract(count: 100, load: { _ in image }) { _, _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

/// Compares the extractor with COLMAP's features of the same images, and times it. The database
/// comes from `colmap feature_extractor --FeatureExtraction.use_gpu 0` with
/// `--ImageReader.camera_model SIMPLE_RADIAL`; images are paired by file name, without extension.
///
///     STUDIOCORE_SIFT_IMAGES=/path/to/images STUDIOCORE_SIFT_REFERENCE=cpu.db \
///         swift test -c release --filter RealSIFTCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_SIFT_REFERENCE"] != nil))
struct RealSIFTCheck {
    @Test func reproducesCOLMAPOnRealImages() async throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(filePath: try #require(environment["STUDIOCORE_SIFT_IMAGES"]))
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        let name = { (url: URL) in url.deletingPathExtension().lastPathComponent }
        let reference = Dictionary(uniqueKeysWithValues: try colmapFeatures(
            at: URL(filePath: try #require(environment["STUDIOCORE_SIFT_REFERENCE"]))
        ).map { (name(URL(filePath: $0.key)), $0.value) })

        let extractor = try SIFTExtractor()
        var results: [Int: SIFTExtractor.Features] = [:]
        let clock = ContinuousClock()
        let start = clock.now
        try await extractor.extract(count: files.count, load: { try .init(contentsOf: files[$0]) }) { results[$0] = $1 }
        let elapsed = clock.now - start

        var total = 0, near = 0, ours = 0
        for (index, features) in results {
            let expected = try #require(reference[name(files[index])])
            total += expected.keypoints.count
            ours += features.keypoints.count
            near += Self.near(expected.keypoints, in: features.keypoints)
        }
        print("""
            sift: \(files.count) images in \(elapsed); \(ours) features, COLMAP \(total); \
            \(total - near) of COLMAP's without one of ours within 0.5 px (\(100 * Double(near) / Double(total))% found)
            """)
        #expect(Double(near) >= 0.99 * Double(total))
    }

    /// How many of `reference` have a keypoint of `keypoints` within 0.5 px.
    private static func near(_ reference: [SIFTExtractor.Keypoint], in keypoints: [SIFTExtractor.Keypoint]) -> Int {
        let cell = { (k: SIFTExtractor.Keypoint) in SIMD2(Int32(k.x * 2), Int32(k.y * 2)) }
        let cells = Dictionary(grouping: keypoints, by: cell)
        return reference.count { k in
            (-1...1).contains { dy in
                (-1...1).contains { dx in
                    cells[cell(k) &+ SIMD2(dx, dy)]?.contains { hypot($0.x - k.x, $0.y - k.y) <= 0.5 } == true
                }
            }
        }
    }
}
