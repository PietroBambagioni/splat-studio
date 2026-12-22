import Accelerate
import Foundation
import Metal

public enum GPUMatcherError: Error, Equatable, LocalizedError {
    case noDevice
    case allocationFailed
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noDevice: "No Metal device is available for matching."
        case .allocationFailed: "The GPU could not allocate memory for matching."
        case .commandFailed(let message): "GPU matching failed: \(message)"
        }
    }
}

/// SIFT matching on the GPU with the rule of COLMAP 4.2.1's CPU brute-force matcher
/// (`FindBestMatchesOneWayBruteForce`, cross-checked), ported from `spike/scripts/gpu_match.py`.
///
/// For uint8 descriptors the dot product is exact in float32 (every partial sum stays below
/// 2^24), so the kernel reproduces COLMAP's integer products. A match of feature i to its best
/// candidate j passes if dot > 0, angle(j) <= maxDistance and angle(j) < maxRatio * angle(second
/// best), with angle = acos(min(dot / 512², 1)); only mutual matches survive, and pairs with
/// fewer than `minMatches` are dropped as COLMAP does.
///
/// One kernel multiplies the descriptors and keeps the best two products of each row as it goes, so no
/// similarity matrix is stored. It runs twice per pair: every feature of A against B, then only the
/// features of B that A chose against A, which is all the mutual check needs.
final class GPUMatcher {
    struct Options: Sendable {
        var maxRatio: Float = 0.8
        var maxDistance: Float = 0.7
        var minMatches = 15
        /// Descriptor products per command buffer, about 0.1 s of work: it bounds the memory of the
        /// results and how long the GPU is kept from drawing the screen.
        var productsPerBatch = 1_500_000_000
    }

    struct PairMatches: Sendable {
        let a: Int64
        let b: Int64
        /// (feature index in `a`, feature index in `b`).
        let matches: [SIMD2<UInt32>]
    }

    private static let source = """
        #include <metal_stdlib>
        using namespace metal;

        #define UNROLL _Pragma("clang loop unroll(full)")

        struct Block { uint rows; uint count; uint otherStart; uint otherCount; };
        struct Params { float maxRatio; float maxDistance; };

        // Ties leave second == best, which fails the ratio test, as in COLMAP.
        static bool passes(float best, float second, constant Params& p) {
            const float inverseSquaredNorm = 1.0f / (512.0f * 512.0f);
            float bestAngle = acos(min(best * inverseSquaredNorm, 1.0f));
            float secondAngle = acos(min(second * inverseSquaredNorm, 1.0f));
            return best > 0.0f && bestAngle <= p.maxDistance && bestAngle < p.maxRatio * secondAngle;
        }

        // A threadgroup of one SIMD group takes a block of up to 32 query rows against every row of
        // another image, and writes the best row for each, or -1 if it fails the tests. Images are padded
        // with zero rows to a multiple of 32, which never win. The loops over matrices must be unrolled:
        // with dynamic indices the compiler keeps the matrices on the stack, 6-8 times slower.
        kernel void bestRows(device const float* descriptors [[buffer(0)]],
                             constant Params& p [[buffer(1)]],
                             device const Block* blocks [[buffer(2)]],
                             device const uint* queryRows [[buffer(3)]],
                             device int* bestRow [[buffer(4)]],
                             uint group [[threadgroup_position_in_grid]],
                             uint t [[thread_index_in_simdgroup]],
                             threadgroup float* query [[threadgroup(0)]],
                             threadgroup float* dots [[threadgroup(1)]]) {
            const Block block = blocks[group];
            const bool used = t < block.count;
            const ulong row = used ? queryRows[block.rows + t] : 0;
            for (uint d = 0; d < 128; ++d) query[t * 128 + d] = used ? descriptors[row * 128 + d] : 0.0f;
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float best = 0.0f, second = 0.0f;
            int index = -1;
            device const float* other = descriptors + (ulong)block.otherStart * 128;
            for (uint base = 0; base < block.otherCount; base += 32) {
                // 32 × 32 products, as 4 × 4 blocks of 8 × 8.
                simdgroup_float8x8 c[4][4];
                UNROLL for (uint i = 0; i < 4; ++i) { UNROLL for (uint j = 0; j < 4; ++j) c[i][j] = simdgroup_float8x8(0.0f); }
                for (uint k = 0; k < 128; k += 8) {
                    simdgroup_float8x8 a[4], b[4];
                    UNROLL for (uint i = 0; i < 4; ++i) {
                        simdgroup_load(a[i], query + i * 8 * 128 + k, 128);
                        simdgroup_load(b[i], other + (base + i * 8) * 128 + k, 128, ulong2(0), true);
                    }
                    UNROLL for (uint i = 0; i < 4; ++i) { UNROLL for (uint j = 0; j < 4; ++j)
                        simdgroup_multiply_accumulate(c[i][j], a[i], b[j], c[i][j]); }
                }
                UNROLL for (uint i = 0; i < 4; ++i) { UNROLL for (uint j = 0; j < 4; ++j)
                    simdgroup_store(c[i][j], dots + i * 8 * 32 + j * 8, 32); }
                simdgroup_barrier(mem_flags::mem_threadgroup);
                for (uint j = 0; j < 32; ++j) {
                    const float value = dots[t * 32 + j];
                    const bool better = value > best;
                    second = better ? best : max(second, value);
                    index = better ? int(base + j) : index;
                    best = better ? value : best;
                }
                simdgroup_barrier(mem_flags::mem_threadgroup);
            }
            bestRow[group * 32 + t] = used && passes(best, second, p) ? index : -1;
        }
        """

    /// Up to 32 query rows, taken from a list of descriptor rows, against one image.
    private struct Block { var rows, count, otherStart, otherCount: UInt32 }
    private struct Params { var maxRatio, maxDistance: Float }

    /// Blocks at work on the GPU; the result has 32 rows per block.
    private struct Run { let commands: any MTLCommandBuffer; let bestRows: any MTLBuffer }

    /// The second pass of a batch: the pairs still in play and, for each, the matches that A chose.
    private struct Check { let run: Run?; let pairs: [(a: Int, b: Int)]; let candidates: [[SIMD2<UInt32>]] }

    private static let blockRows = 32

    let options: Options
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState

    init(options: Options = .init()) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw GPUMatcherError.noDevice
        }
        let compileOptions = MTLCompileOptions()
        compileOptions.mathMode = .safe  // acos at the thresholds must match COLMAP's
        let library = try device.makeLibrary(source: Self.source, options: compileOptions)
        self.options = options
        self.device = device
        self.queue = queue
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "bestRows")!)
    }

    /// Matches every pair of images. `progress` gets the share of pairs done.
    func matchExhaustive(
        _ images: [ColmapDatabase.Descriptors], progress: (Double) -> Void = { _ in }
    ) throws -> [PairMatches] {
        try match(images, partners: images.indices.map { Array(($0 + 1)..<images.count) }, progress: progress)
    }

    /// Matches image `a` with every image in `partners[a]`. `progress` gets the share of pairs done.
    func match(
        _ images: [ColmapDatabase.Descriptors], partners: [[Int]], progress: (Double) -> Void = { _ in }
    ) throws -> [PairMatches] {
        precondition(partners.count == images.count)
        let dimension = ColmapDatabase.siftDimension
        let starts = images.reduce(into: [0]) { $0.append($0.last! + Self.padded($1.count)) }
        let totalRows = starts.last!

        // Batches of pairs of about the same work.
        var batches: [[(a: Int, b: Int)]] = [], products = Int.max
        for a in images.indices {
            for b in partners[a] where images[a].count > 0 && images[b].count > 0 {
                if products >= options.productsPerBatch { batches.append([]); products = 0 }
                batches[batches.count - 1].append((a, b))
                products += images[a].count * images[b].count
            }
        }
        guard !batches.isEmpty else { return [] }

        // All descriptors as float rows; the padding stays zero, as Metal clears new buffers.
        guard let all = device.makeBuffer(length: totalRows * dimension * 4, options: .storageModeShared),
              let everyRow = device.makeBuffer(bytes: (0..<UInt32(totalRows)).map(\.self), length: totalRows * 4, options: .storageModeShared)
        else { throw GPUMatcherError.allocationFailed }
        let floats = all.contents().bindMemory(to: Float.self, capacity: totalRows * dimension)
        for (image, start) in zip(images, starts) where !image.values.isEmpty {
            vDSP_vfltu8(image.values, 1, floats + start * dimension, 1, vDSP_Length(image.values.count))
        }

        /// Every feature of A against B, for each pair of a batch.
        func forward(_ batch: [(a: Int, b: Int)]) throws -> Run? {
            let blocks = batch.flatMap { a, b in blocks(rows: images[a].count, from: starts[a], against: b) }
            return try start(blocks, queryRows: everyRow, descriptors: all)
        }
        func blocks(rows: Int, from first: Int, against other: Int) -> [Block] {
            stride(from: 0, to: rows, by: Self.blockRows).map {
                Block(
                    rows: UInt32(first + $0), count: UInt32(min(Self.blockRows, rows - $0)),
                    otherStart: UInt32(starts[other]), otherCount: UInt32(images[other].count))
            }
        }
        /// The features of B chosen by `bestRows` against A.
        func backward(_ batch: [(a: Int, b: Int)], _ bestRows: UnsafePointer<Int32>) throws -> Check {
            var work: [Block] = [], rows: [UInt32] = [], pairs: [(a: Int, b: Int)] = [], candidates: [[SIMD2<UInt32>]] = []
            var offset = 0
            for (a, b) in batch {
                let chosen = (0..<images[a].count).filter { bestRows[offset + $0] >= 0 }
                    .map { SIMD2(UInt32($0), UInt32(bestRows[offset + $0])) }
                offset += Self.padded(images[a].count)
                guard chosen.count >= max(options.minMatches, 1) else { continue }  // the check only removes matches
                work += blocks(rows: chosen.count, from: rows.count, against: a)
                rows += chosen.map { UInt32(starts[b]) + $0.y }
                pairs.append((a, b))
                candidates.append(chosen)
            }
            guard !rows.isEmpty else { return Check(run: nil, pairs: [], candidates: []) }
            guard let queryRows = device.makeBuffer(bytes: rows, length: rows.count * 4, options: .storageModeShared) else {
                throw GPUMatcherError.allocationFailed
            }
            return Check(run: try start(work, queryRows: queryRows, descriptors: all), pairs: pairs, candidates: candidates)
        }
        var results: [PairMatches] = []
        func collect(_ check: Check) throws {
            guard let run = check.run else { return }
            let bestRows = try finish(run)
            var offset = 0
            for ((a, b), candidates) in zip(check.pairs, check.candidates) {
                let matches = candidates.indices.filter { bestRows[offset + $0] == Int32(candidates[$0].x) }.map { candidates[$0] }
                offset += Self.padded(candidates.count)
                if matches.count >= max(options.minMatches, 1) {
                    results.append(PairMatches(a: images[a].imageID, b: images[b].imageID, matches: matches))
                }
            }
        }

        let totalPairs = batches.reduce(0) { $0 + $1.count }
        var pairsDone = 0
        var next = try forward(batches[0]), check: Check?
        for (index, batch) in batches.enumerated() {
            try Task.checkCancellation()
            // The GPU starts on the next batch while the CPU prepares the second pass of this one.
            let current = next!
            next = index + 1 < batches.count ? try forward(batches[index + 1]) : nil
            let started = try backward(batch, finish(current))
            if let check { try collect(check) }
            check = started
            pairsDone += batch.count
            progress(Double(pairsDone) / Double(totalPairs))
        }
        if let check { try collect(check) }
        return results
    }

    private static func padded(_ rows: Int) -> Int { (rows + blockRows - 1) / blockRows * blockRows }

    private func start(_ blocks: [Block], queryRows: any MTLBuffer, descriptors: any MTLBuffer) throws -> Run {
        guard let blockBuffer = device.makeBuffer(
                bytes: blocks, length: blocks.count * MemoryLayout<Block>.stride, options: .storageModeShared),
              let bestRows = device.makeBuffer(length: blocks.count * Self.blockRows * 4, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw GPUMatcherError.allocationFailed }
        var params = Params(maxRatio: options.maxRatio, maxDistance: options.maxDistance)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(descriptors, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        encoder.setBuffer(blockBuffer, offset: 0, index: 2)
        encoder.setBuffer(queryRows, offset: 0, index: 3)
        encoder.setBuffer(bestRows, offset: 0, index: 4)
        encoder.setThreadgroupMemoryLength(Self.blockRows * ColmapDatabase.siftDimension * 4, index: 0)
        encoder.setThreadgroupMemoryLength(Self.blockRows * Self.blockRows * 4, index: 1)
        encoder.dispatchThreadgroups(
            MTLSize(width: blocks.count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: Self.blockRows, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        return Run(commands: commands, bestRows: bestRows)
    }

    private func finish(_ run: Run) throws -> UnsafePointer<Int32> {
        run.commands.waitUntilCompleted()
        if let error = run.commands.error { throw GPUMatcherError.commandFailed(error.localizedDescription) }
        return UnsafePointer(run.bestRows.contents().bindMemory(to: Int32.self, capacity: run.bestRows.length / 4))
    }
}
