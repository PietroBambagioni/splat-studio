import Foundation
import simd
import SQLite3
import Testing
@testable import StudioCore

/// Two synthetic views of the same points, with known cameras and wrong matches mixed in.
struct SyntheticPair {
    /// `mostlyPlane` has 81.5% of its points on a plane.
    enum Scene { case general, plane, mostlyPlane, rotation, noise, watermark }

    var views: [Int64: ColmapDatabase.View]
    var matches: GPUMatcher.PairMatches
    /// Matches below this index are true ones.
    let trueCount: Int
    /// The true fundamental matrix, x2ᵀ F x1 = 0 in pixels.
    let fundamental: double3x3

    /// `focals` are the true ones; `priors` says which the cameras know. With `sharedCamera` both
    /// views have the same camera, and both focals must be equal.
    init(
        _ scene: Scene, good: Int = 120, bad: Int = 60, focals: (Double, Double) = (1500, 1500),
        priors: (Bool, Bool) = (false, false), sharedCamera: Bool = true, noise: Double = 0.5, seed: UInt64 = 1
    ) {
        var generator = SeededGenerator(seed: seed)
        let width = 1080.0, height = 1920.0
        let center = SIMD2(width / 2, height / 2)
        func uniform(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &generator) }
        func pixel() -> SIMD2<Double> { SIMD2(uniform(0...width), uniform(0...height)) }
        let rotation = double3x3(simd_quatd(angle: 0.15, axis: simd_normalize(SIMD3(0.3, 1, 0.2))))
        let translation = scene == .rotation ? SIMD3<Double>.zero : SIMD3(-0.8, 0.1, 0.25)
        func calibration(_ focal: Double) -> double3x3 {
            double3x3(columns: (SIMD3(focal, 0, 0), SIMD3(0, focal, 0), SIMD3(center.x, center.y, 1)))
        }
        fundamental = calibration(focals.1).inverse.transpose * crossMatrix(translation) * rotation * calibration(focals.0).inverse

        var first: [SIMD2<Double>] = [], second: [SIMD2<Double>] = []
        while first.count < good, scene != .noise {
            let x = pixel()
            if scene == .watermark {  // the same spot of the border in both images
                first.append(SIMD2(uniform(0...60), x.y))
                second.append(first.last!)
                continue
            }
            let ray = SIMD3((x - center) / focals.0, 1)
            let onPlane = scene == .plane || (scene == .mostlyPlane && Double(first.count) < 0.815 * Double(good))
            let depth = onPlane ? 4 / (1 + 0.3 * ray.x - 0.2 * ray.y) : uniform(2...8)
            let point = rotation * (ray * depth) + translation
            let y = SIMD2(point.x, point.y) / point.z * focals.1 + center
            guard point.z > 0.1, y.x > 0, y.y > 0, y.x < width, y.y < height else { continue }
            first.append(x + SIMD2(uniform(-noise...noise), uniform(-noise...noise)))
            second.append(y + SIMD2(uniform(-noise...noise), uniform(-noise...noise)))
        }
        trueCount = first.count
        for _ in 0..<(scene == .noise ? good + bad : bad) { first.append(pixel()); second.append(pixel()) }

        func view(_ points: [SIMD2<Double>], camera: Int64, focal: Double, prior: Bool) -> ColmapDatabase.View {
            .init(points: points.map { SIMD2<Float>($0) }, camera: .init(
                id: camera, width: width, height: height, focal: prior ? focal : 1.2 * height, center: center,
                hasPriorFocal: prior))
        }
        views = [
            1: view(first, camera: 1, focal: focals.0, prior: priors.0),
            2: view(second, camera: sharedCamera ? 1 : 2, focal: focals.1, prior: priors.1),
        ]
        matches = .init(a: 1, b: 2, matches: first.indices.map { SIMD2(UInt32($0), UInt32($0)) })
    }

    func verify() throws -> TwoViewGeometry {
        try #require(try GeometricVerifier().verify([matches], views: views).first)
    }

    /// The share of the true matches among the inliers, and of the inliers that are true matches.
    func agreement(_ geometry: TwoViewGeometry) -> (recall: Double, precision: Double) {
        let right = Double(geometry.inliers.count { Int($0.x) < trueCount })
        return (right / Double(trueCount), right / Double(max(geometry.inliers.count, 1)))
    }
}

struct GeometricVerifierTests {
    @Test(arguments: [1, 2, 3, 4, 5] as [UInt64])
    func findsAGeneralSceneWithAnUnknownSharedFocal(seed: UInt64) throws {
        let pair = SyntheticPair(.general, seed: seed)

        let geometry = try pair.verify()

        #expect(geometry.configuration == .uncalibrated)
        let (recall, precision) = pair.agreement(geometry)
        #expect(recall > 0.98 && precision > 0.95)
        // The estimated matrix also fits the noise-free geometry: its true matches stay within 2 px.
        let f = try #require(geometry.fundamental)
        let errors = pair.matches.matches.prefix(pair.trueCount).map { match in
            squaredSampsonError(f, SIMD2<Double>(pair.views[1]!.points[Int(match.x)]), SIMD2<Double>(pair.views[2]!.points[Int(match.y)]))
        }
        #expect(errors.allSatisfy { $0 < 4 })
    }

    @Test func findsAGeometryAmongManyWrongMatches() throws {
        let pair = SyntheticPair(.general, good: 40, bad: 60, seed: 11)

        let geometry = try pair.verify()

        #expect(geometry.configuration == .uncalibrated)
        #expect(pair.agreement(geometry).recall > 0.9)
    }

    @Test(arguments: [SyntheticPair.Scene.plane, .rotation])
    func callsAPlaneAndAPureRotationPlanarOrPanoramic(scene: SyntheticPair.Scene) throws {
        for priors in [(false, false), (true, true)] {
            let pair = SyntheticPair(scene, priors: priors, seed: 3)

            let geometry = try pair.verify()

            #expect(geometry.configuration == .planarOrPanoramic)
            #expect(pair.agreement(geometry).recall > 0.95)
            #expect(geometry.homography != nil)
        }
    }

    /// The mapper gets only the plane's matches of a planar pair, and a start from one collapses.
    @Test func keepsTheMatchesOffThePlaneOfAMostlyPlanarScene() throws {
        let pair = SyntheticPair(.mostlyPlane, good: 200, bad: 10, seed: 3)

        let geometry = try pair.verify()

        #expect(geometry.configuration == .uncalibrated)
        #expect(pair.agreement(geometry).recall > 0.98)
    }

    @Test func calibratedCamerasGiveTheEssentialMatrix() throws {
        let pair = SyntheticPair(.general, focals: (1500, 1300), priors: (true, true), sharedCamera: false, seed: 5)

        let geometry = try pair.verify()

        #expect(geometry.configuration == .calibrated)
        #expect(pair.agreement(geometry).recall > 0.98)
        let truth = crossMatrix(SIMD3(-0.8, 0.1, 0.25)) * double3x3(simd_quatd(angle: 0.15, axis: simd_normalize(SIMD3(0.3, 1, 0.2))))
        #expect(matrixDistance(try #require(geometry.essential), truth) < 0.02)
    }

    @Test func wrongPriorsAreUncalibrated() throws {
        // Both cameras claim a focal length three times too long.
        var pair = SyntheticPair(.general, priors: (true, true), seed: 6)
        for id in [1, 2] as [Int64] { pair.views[id]!.camera.focal = 4500 }

        #expect(try pair.verify().configuration == .uncalibrated)
    }

    @Test(arguments: [(true, false), (false, true), (false, false)])
    func handlesTwoCamerasWithUnknownFocals(priors: (Bool, Bool)) throws {
        let pair = SyntheticPair(.general, focals: (1500, 1100), priors: priors, sharedCamera: false, seed: 7)

        let geometry = try pair.verify()

        #expect(geometry.configuration == .uncalibrated)
        let (recall, precision) = pair.agreement(geometry)
        #expect(recall > 0.98 && precision > 0.95)
    }

    @Test func rejectsUnrelatedImages() throws {
        for seed in 1...20 as ClosedRange<UInt64> {
            let geometry = try SyntheticPair(.noise, good: 20, bad: 10, seed: seed).verify()
            #expect(geometry.configuration == .degenerate)
            #expect(geometry.inliers.isEmpty && geometry.fundamental == nil && geometry.homography == nil)
        }
    }

    @Test func rejectsPairsWithFewerThanFifteenMatches() throws {
        #expect(try SyntheticPair(.general, good: 14, bad: 0).verify().configuration == .degenerate)
    }

    @Test func survivesRepeatedAndCollinearPoints() throws {
        var pair = SyntheticPair(.general, good: 30, bad: 0)
        for id in [1, 2] as [Int64] {
            pair.views[id]!.points = pair.views[id]!.points.map { _ in SIMD2(500, 700) }
        }
        _ = try pair.verify()
        pair.views[1]!.points = (0..<30).map { SIMD2(Float($0) * 20, Float($0) * 30) }
        _ = try pair.verify()
    }

    @Test func recognizesAWatermark() throws {
        #expect(try SyntheticPair(.watermark, bad: 20).verify().configuration == .watermark)
    }

    @Test func isRepeatableAndKeepsTheOrderOfThePairs() throws {
        // Enough pairs for several batches, each with its own images.
        var views: [Int64: ColmapDatabase.View] = [:]
        var pairs: [GPUMatcher.PairMatches] = []
        for k in 0..<700 {
            let pair = SyntheticPair(k % 3 == 0 ? .noise : .general, good: 16 + k % 40, bad: 10, seed: UInt64(k))
            let a = Int64(2 * k + 1), b = a + 1
            (views[a], views[b]) = (pair.views[1], pair.views[2])
            pairs.append(.init(a: a, b: b, matches: pair.matches.matches))
        }
        var fractions: [Double] = []

        let first = try GeometricVerifier().verify(pairs, views: views) { fractions.append($0) }
        let second = try GeometricVerifier().verify(pairs, views: views)

        #expect(first == second)
        #expect(first.map(\.a) == pairs.map(\.a))
        #expect(fractions.last == 1 && fractions == fractions.sorted() && fractions.count > 1)
        #expect(first.indices.allSatisfy { $0 % 3 == 0 || first[$0].inliers.count >= 15 })
        // Among up to 65 random matches, 15 can agree by chance; COLMAP accepts 5 in 1000 such pairs of IMG_2065.
        #expect(first.indices.count { $0 % 3 == 0 && first[$0].configuration != .degenerate } <= 2)
    }

    @Test func estimatedFocalsStayPhysical() {
        let model = PoseModel(
            rotation: matrix_identity_double3x3, translation: SIMD3(1, 0, 0), logFocals: .zero, unknown: .shared)

        let moved = model.moved(by: SIMD8(0, 0, 0, 0, 0, -10, 0, 0))

        #expect(moved.logFocals == SIMD2(repeating: log(PoseModel.minFocal)))
    }

    @Test func derivativesMatchFiniteDifferences() throws {
        let rotation = double3x3(simd_quatd(angle: 0.4, axis: simd_normalize(SIMD3(1, 2, -1))))
        let translation = simd_normalize(SIMD3(0.5, -0.2, 0.7))
        for unknown in [PoseModel.Unknown.none, .shared, .first, .second] {
            check(PoseModel(rotation: rotation, translation: translation, logFocals: SIMD2(0.2, -0.1), unknown: unknown))
        }
        check(FactoredModel(u: rotation, v: rotation * rotation, sigma: 0.6))

        func check<M: EpipolarModel>(_ model: M) {
            let derivatives = model.derivatives, step = 1e-6
            for parameter in 0..<model.parameterCount {
                var delta = SIMD8<Double>.zero
                delta[parameter] = step
                let change = (model.moved(by: delta).matrix - model.moved(by: -delta).matrix) * (0.5 / step)
                for column in 0..<3 {
                    for row in 0..<3 {
                        #expect(abs(derivatives[3 * column + row][parameter] - change[column][row]) < 1e-7)
                    }
                }
            }
        }
    }

    /// Distance of two matrices defined up to scale and sign, each brought to norm 1.
    func matrixDistance(_ a: double3x3, _ b: double3x3) -> Double {
        func normalized(_ m: double3x3) -> [Double] {
            let values = (0..<9).map { m[$0 / 3][$0 % 3] }
            let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
            return values.map { $0 / norm }
        }
        let (x, y) = (normalized(a), normalized(b))
        func distance(_ sign: Double) -> Double { sqrt(zip(x, y).reduce(0) { $0 + pow($1.0 - sign * $1.1, 2) }) }
        return min(distance(1), distance(-1))
    }
}

struct GeometryDatabaseTests {
    /// The tables of COLMAP 4.2.1 that `views()` and `writeGeometries` use.
    private func database(at url: URL, distortion: Double = 0, model: Int = 2) throws -> ColmapDatabase {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        func hex<T>(_ values: [T]) -> String { values.withUnsafeBytes { $0.map { String(format: "%02X", $0) }.joined() } }
        let sql = """
            CREATE TABLE cameras (camera_id INTEGER PRIMARY KEY, model INTEGER, width INTEGER, height INTEGER, params BLOB, prior_focal_length INTEGER);
            CREATE TABLE images (image_id INTEGER PRIMARY KEY, name TEXT, camera_id INTEGER);
            CREATE TABLE keypoints (image_id INTEGER PRIMARY KEY, rows INTEGER, cols INTEGER, data BLOB);
            CREATE TABLE two_view_geometries (pair_id INTEGER PRIMARY KEY NOT NULL, rows INTEGER NOT NULL, cols INTEGER NOT NULL,
                data BLOB, config INTEGER NOT NULL, F BLOB, E BLOB, H BLOB, qvec BLOB, tvec BLOB, camera1 BLOB, camera2 BLOB);
            INSERT INTO cameras VALUES (4, \(model), 1080, 1920, x'\(hex([2304.0, 540, 960, distortion]))', 1);
            INSERT INTO images VALUES (1, 'a', 4), (2, 'b', 4);
            INSERT INTO keypoints VALUES (1, 2, 6, x'\(hex([10, 20, 1, 0, 0, 1, 30, 40, 1, 0, 0, 1] as [Float]))');
            """
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        return try ColmapDatabase(at: url)
    }

    @Test func readsKeypointsAndCameras() throws {
        let sandbox = try Sandbox()
        let views = try database(at: sandbox.folder.appending(path: "database.db")).views()

        #expect(views[1]?.points == [SIMD2(10, 20), SIMD2(30, 40)])
        #expect(views[2]?.points == [])
        let camera = try #require(views[1]?.camera)
        #expect(camera.id == 4 && camera.width == 1080 && camera.height == 1920 && camera.hasPriorFocal)
        #expect(camera.focal == 2304 && camera.center == SIMD2(540, 960))
    }

    @Test func refusesCamerasItCannotVerify() throws {
        let sandbox = try Sandbox()
        let distorted = try database(at: sandbox.folder.appending(path: "distorted.db"), distortion: 0.1)
        #expect(throws: ColmapDatabaseError.unsupportedCamera(cameraID: 4, model: 2)) { try distorted.views() }
        let pinhole = try database(at: sandbox.folder.appending(path: "pinhole.db"), model: 1)
        #expect(throws: ColmapDatabaseError.unsupportedCamera(cameraID: 4, model: 1)) { try pinhole.views() }
    }

    @Test func writesGeometriesAsCOLMAPDoes() throws {
        let sandbox = try Sandbox()
        let url = sandbox.folder.appending(path: "database.db")
        let store = try database(at: url)
        let f = double3x3(rows: [SIMD3(1, 2, 3), SIMD3(4, 5, 6), SIMD3(7, 8, 9)])

        try store.writeGeometries([
            .init(a: 1, b: 2, configuration: .uncalibrated, inliers: [SIMD2(5, 6), SIMD2(7, 8)], fundamental: f),
            .init(a: 1, b: 3),
        ])

        var handle: OpaquePointer?, statement: OpaquePointer?
        sqlite3_open(url.path(percentEncoded: false), &handle)
        defer { sqlite3_close(handle) }
        let sql = "SELECT pair_id, rows, cols, data, config, F, typeof(E), typeof(H), typeof(data) FROM two_view_geometries ORDER BY pair_id"
        sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        func values<T>(_ column: Int32, as: T.Type) -> [T] {
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0 else { return [] }
            return Array(UnsafeRawBufferPointer(start: sqlite3_column_blob(statement, column), count: count).bindMemory(to: T.self))
        }
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        #expect(sqlite3_column_int64(statement, 0) == ColmapDatabase.pairID(1, 2))
        #expect(sqlite3_column_int(statement, 1) == 2 && sqlite3_column_int(statement, 2) == 2)
        #expect(values(3, as: UInt32.self) == [5, 6, 7, 8])
        #expect(sqlite3_column_int(statement, 4) == 3)
        #expect(values(5, as: Double.self) == [1, 2, 3, 4, 5, 6, 7, 8, 9])
        #expect(String(cString: sqlite3_column_text(statement, 6)) == "null")
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        #expect(sqlite3_column_int(statement, 1) == 0 && sqlite3_column_int(statement, 2) == 2)
        #expect(sqlite3_column_int(statement, 4) == 1)
        #expect(String(cString: sqlite3_column_text(statement, 8)) == "null")
    }
}

/// Compares the verifier with COLMAP's `geometric_verifier` on the raw matches of a real database that
/// COLMAP verified. With `STUDIOCORE_VERIFY_OUT`, a copy of the database, it replaces COLMAP's geometries
/// there, so that the mapper can run on the result.
///
///     STUDIOCORE_VERIFY_REFERENCE=verified.db [STUDIOCORE_VERIFY_OUT=copy.db] \
///         swift test -c release --filter RealVerifierCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_VERIFY_REFERENCE"] != nil))
struct RealVerifierCheck {
    @Test func agreesWithCOLMAP() throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["STUDIOCORE_VERIFY_REFERENCE"])
        let database = try ColmapDatabase(at: URL(filePath: environment["STUDIOCORE_VERIFY_OUT"] ?? path))
        let pairs = try database.matches().sorted { $0.key < $1.key }.map { id, matches in
            GPUMatcher.PairMatches(
                a: (id - id % ColmapDatabase.maxImageID) / ColmapDatabase.maxImageID, b: id % ColmapDatabase.maxImageID,
                matches: matches)
        }
        let views = try database.views()
        let clock = ContinuousClock()
        let start = clock.now
        let results = try GeometricVerifier().verify(pairs, views: views)
        let elapsed = clock.now - start

        let reference = try geometries(at: path)
        var kept = 0, lost: [Int] = [], extra: [Int] = [], sameConfiguration = 0, ratios: [Double] = [], overlaps: [Double] = []
        for result in results {
            let (configuration, inliers) = reference[ColmapDatabase.pairID(result.a, result.b)] ?? (1, [])
            guard inliers.count >= 15 else {
                if !result.inliers.isEmpty { extra.append(result.inliers.count) }
                continue
            }
            guard !result.inliers.isEmpty else { lost.append(inliers.count); continue }
            kept += 1
            if configuration == result.configuration.rawValue { sameConfiguration += 1 }
            ratios.append(Double(result.inliers.count) / Double(inliers.count))
            overlaps.append(Double(inliers.intersection(result.inliers).count) / Double(inliers.count))
        }
        func quantiles(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return [0.01, 0.05, 0.5, 0.95].map { String(format: "%.2f", sorted[Int(Double(sorted.count) * $0)]) }.joined(separator: " ")
        }
        print("""
            verified \(pairs.count) pairs in \(elapsed): \(results.count { !$0.inliers.isEmpty }), COLMAP \(kept + lost.count)
            both \(kept), same configuration \(sameConfiguration); lost \(lost.count) with at most \(lost.max() ?? 0) inliers, \
            extra \(extra.count) with at most \(extra.max() ?? 0)
            inliers against COLMAP's, 1/5/50/95%: \(quantiles(ratios)); share of COLMAP's inliers found: \(quantiles(overlaps))
            """)
        if environment["STUDIOCORE_VERIFY_OUT"] != nil { try database.writeGeometries(results) }
        // COLMAP's own RANSAC is unseeded: verified twice, up to 1.9% of the pairs of truck change, all with
        // fewer than 20 inliers. So only pairs well above the minimum have to be the same.
        #expect(lost.allSatisfy { $0 < 25 } && extra.allSatisfy { $0 < 25 })
        #expect(abs(extra.count - lost.count) <= (kept + lost.count) / 50)
    }

    private func geometries(at path: String) throws -> [Int64: (configuration: Int64, inliers: Set<SIMD2<UInt32>>)] {
        var handle: OpaquePointer?, statement: OpaquePointer?
        #expect(sqlite3_open_v2("file:\(path)?mode=ro", &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        sqlite3_prepare_v2(handle, "SELECT pair_id, config, rows, data FROM two_view_geometries", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var result: [Int64: (configuration: Int64, inliers: Set<SIMD2<UInt32>>)] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let count = Int(sqlite3_column_int64(statement, 2))
            let values = sqlite3_column_blob(statement, 3).map {
                Array(UnsafeRawBufferPointer(start: $0, count: count * 8).bindMemory(to: SIMD2<UInt32>.self))
            } ?? []
            result[sqlite3_column_int64(statement, 0)] = (sqlite3_column_int64(statement, 1), Set(values))
        }
        return result
    }
}
