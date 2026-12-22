import Foundation
import simd

/// How two images see the scene; the raw values are COLMAP 4.2.1's `TwoViewGeometry` configurations.
enum TwoViewConfiguration: Int64, Sendable {
    /// No geometry with enough inliers.
    case degenerate = 1
    case calibrated = 2
    case uncalibrated = 3
    case planarOrPanoramic = 6
    /// The matches are an overlay at a fixed place on the images, not the scene.
    case watermark = 7
}

/// The verified geometry of a pair of images, `a` < `b`.
struct TwoViewGeometry: Sendable, Equatable {
    let a: Int64
    let b: Int64
    var configuration = TwoViewConfiguration.degenerate
    /// (feature index in `a`, feature index in `b`), in the order of the raw matches.
    var inliers: [SIMD2<UInt32>] = []
    /// x_bᵀ F x_a = 0, in pixels.
    var fundamental: double3x3?
    /// Only when both focal lengths are known.
    var essential: double3x3?
    /// x_b ~ H x_a, in pixels.
    var homography: double3x3?
}

/// Geometric verification of raw matches, in place of COLMAP 4.2.1's `geometric_verifier`: the same models,
/// error (squared Sampson or transfer error up to 4 px), score (MSAC), decisions and output. COLMAP
/// spends 10,000 trials of a double-precision solver on every pair without a geometry; here the trials
/// run on the GPU (`GeometrySearch`) and the CPU refines the best ones (`refined`).
///
/// Which model fits the epipolar geometry depends on what is known of the focal lengths, as in COLMAP: a
/// pose, a pose with one unknown focal (shared by both views, or of one view), or any fundamental matrix.
///
/// The samples are seeded by the pair, so the same matches always give the same result.
struct GeometricVerifier {
    static let maxError = 4.0
    static let minInliers = 15
    /// A homography with more than this share of the epipolar inliers means a plane or a pure rotation.
    /// COLMAP has 0.8, but its homographies, fitted without normalizing the points, have fewer inliers:
    /// this calls as many pairs planar as COLMAP does.
    static let maxHomographyRatio = 0.83
    /// The known focals are trusted if the pose keeps more than this share of the free matrix's inliers.
    static let minCalibratedRatio = 0.95

    private static let pairsPerBatch = 256

    /// A model with its support on all matches of the pair.
    private struct Fit<Model> {
        let model: Model
        let score: Double
        let inliers: [Bool]
        let count: Int
        var passes: Bool { count >= GeometricVerifier.minInliers }
    }

    /// The geometry of every pair, in the order of `pairs`. `views` has the images by id; `progress` gets
    /// the share of pairs done.
    func verify(
        _ pairs: [GPUMatcher.PairMatches], views: [Int64: ColmapDatabase.View], progress: (Double) -> Void = { _ in }
    ) throws -> [TwoViewGeometry] {
        let search = try GeometrySearch()
        let usable = pairs.indices.filter { pairs[$0].matches.count >= Self.minInliers }
        let batches = stride(from: 0, to: usable.count, by: Self.pairsPerBatch).map {
            usable[$0..<min($0 + Self.pairsPerBatch, usable.count)]
        }
        /// Starts the search on a batch of pairs.
        func start(_ batch: ArraySlice<Int>) throws -> (work: [(index: Int, problem: GeometrySearch.Problem)], running: GeometrySearch.Batch) {
            let work = batch.map { index in
                let pair = pairs[index], first = views[pair.a]!.points, second = views[pair.b]!.points
                let seed = UInt32(truncatingIfNeeded: ColmapDatabase.pairID(pair.a, pair.b) &* 0x9E37_79B1)
                return (index, GeometrySearch.Problem(seed: seed, points: pair.matches.map {
                    SIMD4(lowHalf: first[Int($0.x)], highHalf: second[Int($0.y)])
                }))
            }
            return (work, try search.start(work.map(\.1), maxError: Float(Self.maxError)))
        }
        var results = pairs.map { TwoViewGeometry(a: $0.a, b: $0.b) }
        var next = try batches.first.map(start)
        for index in batches.indices {
            try Task.checkCancellation()
            let (work, running) = next!
            // The GPU searches the next batch while the CPU refines this one.
            next = index + 1 < batches.count ? try start(batches[index + 1]) : nil
            let candidates = try search.finish(running)
            let geometries = parallelMap(count: work.count) { k in
                let pair = pairs[work[k].index]
                return Self.geometry(
                    of: pair, points: work[k].problem.points.map { PointPair($0) }, candidates: candidates[k],
                    cameras: (views[pair.a]!.camera, views[pair.b]!.camera))
            }
            for (k, geometry) in geometries.enumerated() { results[work[k].index] = geometry }
            progress(Double(batches[index].endIndex) / Double(usable.count))
        }
        return results
    }

    /// COLMAP's choice between the models of a pair (`EstimateTwoViewGeometry`).
    private static func geometry(
        of pair: GPUMatcher.PairMatches, points: [PointPair], candidates: GeometrySearch.Candidates,
        cameras: (ColmapDatabase.Camera, ColmapDatabase.Camera)
    ) -> TwoViewGeometry {
        var result = TwoViewGeometry(a: pair.a, b: pair.b)
        let homography = bestHomography(candidates.homographies, points)
        /// More inliers in the homography than `maxHomographyRatio` of `count`.
        func isPlanar(against count: Int) -> Bool {
            Double(homography?.count ?? 0) > maxHomographyRatio * Double(count)
        }
        func finish(_ configuration: TwoViewConfiguration, _ inliers: [Bool]) -> TwoViewGeometry {
            result.homography = homography?.model
            result.inliers = zip(pair.matches, inliers).filter(\.1).map(\.0)
            result.configuration = isWatermark(points, inliers: inliers, cameras: cameras) ? .watermark : configuration
            return result
        }
        let epipolar = EpipolarFrame(points, cameras: cameras)
        let known = (cameras.0.hasPriorFocal, cameras.1.hasPriorFocal)

        if known.0 && known.1 {
            let pose = epipolar.best(candidates.fundamentals) { epipolar.pose($0, unknown: .none) }
            let free = epipolar.best(candidates.fundamentals) { FactoredModel(fundamental: $0) }
            let (poseCount, freeCount) = (pose?.count ?? 0, free?.count ?? 0)
            func strongest(_ fits: [(count: Int, inliers: [Bool])?]) -> [Bool] {
                fits.compactMap(\.self).max { $0.count < $1.count }!.inliers
            }
            let planarSupport = homography.map { ($0.count, $0.inliers) }
            if let pose, pose.passes, Double(poseCount) > minCalibratedRatio * Double(freeCount) {
                result.essential = pose.model.essential
                result.fundamental = epipolar.inPixels(pose.model.matrix)
                let epipolarSupport = [(pose.count, pose.inliers), free.map { ($0.count, $0.inliers) }]
                return isPlanar(against: poseCount)
                    ? finish(.planarOrPanoramic, strongest(epipolarSupport + [planarSupport]))
                    : finish(.calibrated, strongest(epipolarSupport))
            }
            if let free, free.passes {
                result.fundamental = epipolar.inPixels(free.model.matrix)
                return isPlanar(against: freeCount)
                    ? finish(.planarOrPanoramic, strongest([(free.count, free.inliers), planarSupport]))
                    : finish(.uncalibrated, free.inliers)
            }
        } else if cameras.0.id == cameras.1.id || known.0 || known.1 {
            let unknown: PoseModel.Unknown = known.0 ? .second : known.1 ? .first : .shared
            let pose = epipolar.best(candidates.fundamentals) { epipolar.pose($0, unknown: unknown) }
            if let pose, pose.passes, !isPlanar(against: pose.count) {
                result.fundamental = epipolar.inPixels(pose.model.matrix)
                return finish(.uncalibrated, pose.inliers)
            }
        } else if let free = epipolar.best(candidates.fundamentals, model: { FactoredModel(fundamental: $0) }),
                  free.passes || homography?.passes == true {
            result.fundamental = epipolar.inPixels(free.model.matrix)
            guard isPlanar(against: free.count) else { return finish(.uncalibrated, free.inliers) }
            return finish(.planarOrPanoramic, homography!.count >= free.count ? homography!.inliers : free.inliers)
        }
        guard let homography, homography.passes else { return result }
        return finish(.planarOrPanoramic, homography.inliers)
    }

    /// The points of a pair centered on the principal points and in units of the image size, where the
    /// epipolar models are fitted.
    private struct EpipolarFrame {
        let points: [PointPair]
        let scale: Double
        let center: PointPair
        let focals: SIMD2<Double>

        init(_ pixels: [PointPair], cameras: (ColmapDatabase.Camera, ColmapDatabase.Camera)) {
            let scale = 1 / max(cameras.0.width, cameras.0.height, cameras.1.width, cameras.1.height)
            let center = PointPair(lowHalf: cameras.0.center, highHalf: cameras.1.center)
            points = pixels.map { ($0 - center) * scale }
            focals = SIMD2(cameras.0.focal, cameras.1.focal) * scale
            (self.scale, self.center) = (scale, center)
        }

        func pose(_ f: double3x3, unknown: PoseModel.Unknown) -> PoseModel? {
            PoseModel(fundamental: f, focals: focals, unknown: unknown)
        }

        /// F of this frame for pixel coordinates.
        func inPixels(_ f: double3x3) -> double3x3 {
            func normalization(_ x: Double, _ y: Double) -> double3x3 {
                double3x3(columns: (SIMD3(scale, 0, 0), SIMD3(0, scale, 0), SIMD3(-scale * x, -scale * y, 1)))
            }
            return normalization(center.z, center.w).transpose * f * normalization(center.x, center.y)
        }

        /// F for pixel coordinates in this frame.
        private func fromPixels(_ f: double3x3) -> double3x3 {
            func inverse(_ x: Double, _ y: Double) -> double3x3 {
                double3x3(columns: (SIMD3(1 / scale, 0, 0), SIMD3(0, 1 / scale, 0), SIMD3(x, y, 1)))
            }
            return inverse(center.z, center.w).transpose * f * inverse(center.x, center.y)
        }

        /// The best model from the candidates: each is brought to the model's form with `model`, then
        /// refined on its inliers as long as its score improves, as LO-RANSAC does. Four candidates are
        /// enough for a pair with a clear geometry, and a weak one gets them all.
        func best<Model: EpipolarModel>(
            _ candidates: [GeometrySearch.Candidate], model: (double3x3) -> Model?
        ) -> Fit<Model>? {
            let limit = GeometricVerifier.maxError * GeometricVerifier.maxError * scale * scale
            func support(_ f: double3x3) -> (score: Double, inliers: [Bool], count: Int) {
                GeometricVerifier.support(points, limit: limit) { squaredSampsonError(f, SIMD2($0.x, $0.y), SIMD2($0.z, $0.w)) }
            }
            var best: Fit<Model>?
            for (rank, candidate) in candidates.enumerated() {
                if rank >= 4, let best, best.count >= 2 * GeometricVerifier.minInliers { break }
                let f = fromPixels(candidate.matrix)
                guard let start = model(f) else { continue }
                let fit = GeometricVerifier.locallyOptimized(
                    points, start: start, startInliers: support(f).inliers, minimum: start.parameterCount + 1,
                    refine: { refined($0, on: $1) }, support: { support($0.matrix) })
                if let fit, fit.score < best?.score ?? .infinity { best = fit }
            }
            return best
        }
    }

    private static func bestHomography(_ candidates: [GeometrySearch.Candidate], _ points: [PointPair]) -> Fit<double3x3>? {
        func support(_ h: double3x3) -> (score: Double, inliers: [Bool], count: Int) {
            Self.support(points, limit: maxError * maxError) { squaredTransferError(h, $0) }
        }
        return candidates.prefix(2).compactMap { candidate in
            locallyOptimized(
                points, start: candidate.matrix, startInliers: support(candidate.matrix).inliers, minimum: 5,
                refine: { fittedHomography($1) ?? $0 }, support: support)
        }.min { $0.score < $1.score }
    }

    /// Inliers and MSAC score of a model with the given squared error.
    private static func support(
        _ points: [PointPair], limit: Double, error: (PointPair) -> Double
    ) -> (score: Double, inliers: [Bool], count: Int) {
        var score = 0.0, count = 0
        let inliers = points.map { point in
            let value = error(point)
            guard value <= limit else {  // also NaN
                score += limit
                return false
            }
            score += value
            count += 1
            return true
        }
        return (score, inliers, count)
    }

    /// COLMAP's local optimization: refit on the inliers while the score improves, up to 10 times. The
    /// first refit uses `startInliers`, the inliers of the sampled matrix, since bringing that matrix to
    /// the model's form can lose some.
    private static func locallyOptimized<Model>(
        _ points: [PointPair], start: Model, startInliers: [Bool], minimum: Int,
        refine: (Model, [PointPair]) -> Model, support: (Model) -> (score: Double, inliers: [Bool], count: Int)
    ) -> Fit<Model>? {
        var best: Fit<Model>?
        var model = start, inliers = startInliers
        for _ in 0..<10 {
            let selected = zip(points, inliers).filter(\.1).map(\.0)
            guard selected.count >= minimum else { break }
            model = refine(model, selected)
            let (score, found, count) = support(model)
            guard score < best?.score ?? .infinity else { break }
            best = Fit(model: model, score: score, inliers: found, count: count)
            inliers = found
        }
        return best
    }

    /// Whether the inliers lie on the border of both images and most of them moved by the same offset
    /// (COLMAP's `DetectWatermarkMatches`). With the 70% COLMAP asks for, the median offset is the
    /// watermark's, so it needs no sampling.
    private static func isWatermark(
        _ points: [PointPair], inliers: [Bool], cameras: (ColmapDatabase.Camera, ColmapDatabase.Camera)
    ) -> Bool {
        let selected = zip(points, inliers).filter(\.1).map(\.0)
        let minRatio = 0.7
        func onBorder(_ x: Double, _ y: Double, _ camera: ColmapDatabase.Camera) -> Bool {
            let border = 0.1 * (camera.width * camera.width + camera.height * camera.height).squareRoot()
            return x < border || y < border || x > camera.width - border || y > camera.height - border
        }
        let atBorder = selected.count { onBorder($0.x, $0.y, cameras.0) && onBorder($0.z, $0.w, cameras.1) }
        guard !selected.isEmpty, Double(atBorder) >= minRatio * Double(selected.count) else { return false }
        let offsets = selected.map { SIMD2($0.z - $0.x, $0.w - $0.y) }
        let median = SIMD2(offsets.map(\.x).sorted()[offsets.count / 2], offsets.map(\.y).sorted()[offsets.count / 2])
        let still = offsets.count { simd_distance_squared($0, median) <= maxError * maxError }
        return Double(still) >= minRatio * Double(selected.count)
    }
}

/// `body` of 0..<count on all cores, in order.
private func parallelMap<T: Sendable>(count: Int, _ body: (Int) -> T) -> [T] {
    [T](unsafeUninitializedCapacity: count) { buffer, initialized in
        nonisolated(unsafe) let base = buffer.baseAddress
        withoutActuallyEscaping(body) { body in
            nonisolated(unsafe) let body = body
            DispatchQueue.concurrentPerform(iterations: count) { (base! + $0).initialize(to: body($0)) }
        }
        initialized = count
    }
}
