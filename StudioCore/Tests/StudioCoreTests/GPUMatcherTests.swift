import Foundation
import Testing
@testable import StudioCore

/// COLMAP 4.2.1's brute-force rule on the CPU, with integer dot products and Double angles:
/// the reference the GPU must reproduce.
func referenceMatches(
    _ a: ColmapDatabase.Descriptors, _ b: ColmapDatabase.Descriptors, maxRatio: Double = 0.8,
    maxDistance: Double = 0.7
) -> [SIMD2<UInt32>] {
    let dimension = ColmapDatabase.siftDimension
    func dot(_ x: [UInt8], _ i: Int, _ y: [UInt8], _ j: Int) -> Int {
        (0..<dimension).reduce(0) { $0 + Int(x[i * dimension + $1]) * Int(y[j * dimension + $1]) }
    }
    let dots = (0..<a.count).map { i in (0..<b.count).map { j in dot(a.values, i, b.values, j) } }
    func best(_ values: [Int]) -> Int? {
        var best = 0, second = 0, index: Int?
        for (k, value) in values.enumerated() {
            if value > best { second = best; best = value; index = k } else if value > second { second = value }
        }
        let angle = { (value: Int) in acos(min(Double(value) / (512 * 512), 1)) }
        guard best > 0, angle(best) <= maxDistance, angle(best) < maxRatio * angle(second) else { return nil }
        return index
    }
    let forB = (0..<b.count).map { j in best((0..<a.count).map { dots[$0][j] }) }
    return (0..<a.count).compactMap { i in
        guard let j = best(dots[i]), forB[j] == i else { return nil }
        return SIMD2(UInt32(i), UInt32(j))
    }
}

/// SIFT-like descriptors: random directions scaled to norm 512 and rounded to uint8, so the
/// angles fall in the range the thresholds work on. `copies` rows of each image after the first
/// are noisy copies of rows of the previous image, so true matches exist.
func syntheticDescriptors(counts: [Int], copies: Int, seed: UInt64) -> [ColmapDatabase.Descriptors] {
    var generator = SeededGenerator(seed: seed)
    let dimension = ColmapDatabase.siftDimension
    func random() -> [Double] { (0..<dimension).map { _ in Double.random(in: 0..<1, using: &generator) } }
    func quantize(_ vector: [Double]) -> [UInt8] {
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        return vector.map { UInt8(min(255, max(0, ($0 / norm * 512).rounded()))) }
    }
    var images: [ColmapDatabase.Descriptors] = []
    var previous: [[Double]] = []
    for (index, count) in counts.enumerated() {
        let rows = (0..<count).map { row in
            row < copies && !previous.isEmpty
                ? previous[row % previous.count].map { $0 + Double.random(in: -0.15...0.15, using: &generator) }
                : random()
        }
        images.append(.init(imageID: Int64(index + 1), name: "\(index).jpg", values: rows.flatMap(quantize)))
        previous = rows
    }
    return images
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {  // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct GPUMatcherTests {
    let images = syntheticDescriptors(counts: [300, 250, 0, 280, 40], copies: 120, seed: 7)

    func expected(minMatches: Int) -> [String: [SIMD2<UInt32>]] {
        var pairs: [String: [SIMD2<UInt32>]] = [:]
        for a in images.indices {
            for b in images.indices where b > a {
                let matches = referenceMatches(images[a], images[b])
                if matches.count >= minMatches { pairs["\(images[a].imageID)-\(images[b].imageID)"] = matches }
            }
        }
        return pairs
    }

    func run(_ options: GPUMatcher.Options) throws -> [String: [SIMD2<UInt32>]] {
        let results = try GPUMatcher(options: options).matchExhaustive(images)
        return Dictionary(uniqueKeysWithValues: results.map { ("\($0.a)-\($0.b)", $0.matches) })
    }

    @Test func reproducesCOLMAPBruteForce() throws {
        let reference = expected(minMatches: 15)
        #expect(reference.count >= 2, "the synthetic set must contain matching pairs")
        #expect(reference.values.contains { $0.count >= 50 })
        #expect(try run(.init()) == reference)
    }

    @Test func smallBatchesGiveTheSameMatches() throws {
        // From a couple of pairs per batch down to one, smaller than any pair.
        for products in [100_000, 1] {
            var options = GPUMatcher.Options()
            options.productsPerBatch = products
            #expect(try run(options) == expected(minMatches: 15))
        }
    }

    @Test(arguments: [1, 31, 32, 33, 64])
    func imagesOfAnySizeAreMatchedWhole(count: Int) throws {
        // The kernel works on blocks of 32 rows: every row counts, and none of the padding does.
        let images = syntheticDescriptors(counts: [count, 70, count], copies: 70, seed: 3)
        var options = GPUMatcher.Options()
        options.minMatches = 1

        let results = try GPUMatcher(options: options).matchExhaustive(images)

        for (a, b) in [(0, 1), (0, 2), (1, 2)] {
            let found = results.first { $0.a == images[a].imageID && $0.b == images[b].imageID }?.matches ?? []
            #expect(found == referenceMatches(images[a], images[b]))
        }
    }

    @Test func progressCountsPairs() throws {
        // One pair per batch: 6 pairs of 4 images.
        let images = syntheticDescriptors(counts: [20, 20, 20, 20], copies: 0, seed: 1)
        var options = GPUMatcher.Options()
        options.productsPerBatch = 1
        var fractions: [Double] = []
        _ = try GPUMatcher(options: options).matchExhaustive(images) { fractions.append($0) }
        #expect(fractions == (1...6).map { Double($0) / 6 })
    }

    @Test func imagesWithoutFeaturesGiveNoMatches() throws {
        let images = syntheticDescriptors(counts: [0, 0], copies: 0, seed: 1)
        #expect(try GPUMatcher().matchExhaustive(images).isEmpty)
        #expect(try GPUMatcher().matchExhaustive([]).isEmpty)
    }

    @Test func stopsWhenCancelled() async throws {
        let images = self.images
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try GPUMatcher().matchExhaustive(images)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func matchesOnlyTheGivenPartners() throws {
        // Partners that are not contiguous, before and after the image, and a pair below the minimum.
        let partners = [[1, 3], [0, 4], [], [], [0, 1, 3]]
        var reference: [String: [SIMD2<UInt32>]] = [:]
        for (a, list) in partners.enumerated() {
            for b in list {
                let matches = referenceMatches(images[a], images[b])
                if matches.count >= 15 { reference["\(images[a].imageID)-\(images[b].imageID)"] = matches }
            }
        }
        #expect(reference.count >= 2)

        let results = try GPUMatcher().match(images, partners: partners)

        #expect(Dictionary(uniqueKeysWithValues: results.map { ("\($0.a)-\($0.b)", $0.matches) }) == reference)
    }

    @Test func pairsBelowTheMinimumAreDropped() throws {
        var options = GPUMatcher.Options()
        options.minMatches = 1
        let all = try run(options)
        let reference = expected(minMatches: 1)
        #expect(all == reference)
        #expect(all.count > (try run(.init())).count || reference.values.allSatisfy { $0.count >= 15 })
    }
}

/// Compares the GPU matcher with COLMAP's CPU brute force on real features. Needs a database
/// matched by `colmap exhaustive_matcher --FeatureMatching.use_gpu 0
/// --SiftMatching.cpu_brute_force_matcher 1`, or by `sequential_matcher` with the same options and
/// `--SequentialMatching.overlap N` (then set `STUDIOCORE_MATCH_OVERLAP=N`). The GPU matcher reads
/// only descriptors, so the features may come from the same database.
///
///     STUDIOCORE_MATCH_FEATURES=features.db STUDIOCORE_MATCH_REFERENCE=cpu.db \
///         [STUDIOCORE_MATCH_OVERLAP=10] swift test -c release --filter RealGPUMatcherCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_MATCH_REFERENCE"] != nil))
struct RealGPUMatcherCheck {
    @Test func reproducesCOLMAPOnRealFeatures() throws {
        let environment = ProcessInfo.processInfo.environment
        let features = try ColmapDatabase(at: URL(filePath: try #require(environment["STUDIOCORE_MATCH_FEATURES"])))
        let reference = try ColmapDatabase(at: URL(filePath: try #require(environment["STUDIOCORE_MATCH_REFERENCE"]))).matches()

        let images = try features.descriptors()
        let clock = ContinuousClock()
        let start = clock.now
        let results = if let overlap = environment["STUDIOCORE_MATCH_OVERLAP"].flatMap(Int.init) {
            try GPUMatcher().match(
                images, partners: SfMStep.sequentialPartners(names: images.map(\.name), overlap: overlap))
        } else {
            try GPUMatcher().matchExhaustive(images)
        }
        let elapsed = clock.now - start

        var gpu: [Int64: Set<SIMD2<UInt32>>] = [:]
        for pair in results {
            // The database orders each pair by image ID, as `writeMatches` does.
            gpu[ColmapDatabase.pairID(pair.a, pair.b)] =
                Set(pair.a < pair.b ? pair.matches : pair.matches.map { SIMD2($0.y, $0.x) })
        }
        let referenceCount = reference.values.reduce(0) { $0 + $1.count }
        let reproduced = reference.reduce(0) { total, entry in
            total + entry.value.filter { gpu[entry.key]?.contains($0) == true }.count
        }
        let extra = gpu.reduce(0) { total, entry in
            total + entry.value.subtracting(reference[entry.key] ?? []).count
        }
        print("""
            gpu: \(images.count) images, \(results.count) pairs, \(gpu.values.reduce(0) { $0 + $1.count }) matches in \(elapsed)
            cpu: \(reference.count) pairs, \(referenceCount) matches; reproduced \(reproduced), extra on gpu \(extra)
            """)
        #expect(Double(reproduced) >= 0.99 * Double(referenceCount))
        #expect(Double(extra) <= 0.01 * Double(referenceCount))
    }
}
