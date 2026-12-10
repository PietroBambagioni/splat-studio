import Accelerate
import Foundation
import Metal
import MetalPerformanceShaders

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
/// 2^24), so `MPSMatrixMultiplication` reproduces COLMAP's integer products. A match of feature
/// i to its best candidate j passes if dot > 0, angle(j) <= maxDistance and
/// angle(j) < maxRatio * angle(second best), with angle = acos(min(dot / 512², 1)); only mutual
/// matches survive, and pairs with fewer than `minMatches` are dropped as COLMAP does.
final class GPUMatcher {
    struct Options: Sendable {
        var maxRatio: Float = 0.8
        var maxDistance: Float = 0.7
        var minMatches = 15
        /// Floats per similarity matrix: one image is matched against as many following images as
        /// fit. Two matrices are allocated, 1 GiB in total at the default; they grow to the largest
        /// pair when one pair does not fit (2 GiB for two images of 16384 descriptors).
        var maxMatrixElements = 1 << 27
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

        struct Params {
            uint rows;
            uint columns;
            uint segments;
            float maxRatio;
            float maxDistance;
        };

        static bool passes(float best, float second, constant Params& p) {
            const float inverseSquaredNorm = 1.0f / (512.0f * 512.0f);
            float bestAngle = acos(min(best * inverseSquaredNorm, 1.0f));
            float secondAngle = acos(min(second * inverseSquaredNorm, 1.0f));
            return best > 0.0f && bestAngle <= p.maxDistance && bestAngle < p.maxRatio * secondAngle;
        }

        // Best row of rows [start, end) for column `column` of a row-major matrix, or -1 if it
        // fails the tests. Ties leave second == best, which fails the ratio test, as in COLMAP.
        static int bestRow(device const float* dots, uint start, uint end, uint column, constant Params& p) {
            float best = 0.0f, second = 0.0f;
            int index = -1;
            for (uint row = start; row < end; ++row) {
                float value = dots[(ulong)row * p.columns + column];
                if (value > best) { second = best; best = value; index = int(row - start); }
                else if (value > second) { second = value; }
            }
            return passes(best, second, p) ? index : -1;
        }

        kernel void bestInColumns(device const float* dots [[buffer(0)]],
                                  constant Params& p [[buffer(1)]],
                                  device int* best [[buffer(2)]],
                                  uint column [[thread_position_in_grid]]) {
            if (column >= p.columns) return;
            best[column] = bestRow(dots, 0, p.rows, column, p);
        }

        // Rows are split into `segments` blocks (one per image); thread (column, segment) finds
        // the best row of its block, as an index within the block.
        kernel void bestInColumnSegments(device const float* dots [[buffer(0)]],
                                         constant Params& p [[buffer(1)]],
                                         device const uint* segmentStarts [[buffer(2)]],
                                         device int* best [[buffer(3)]],
                                         uint2 position [[thread_position_in_grid]]) {
            uint column = position.x, segment = position.y;
            if (column >= p.columns || segment >= p.segments) return;
            best[segment * p.columns + column] =
                bestRow(dots, segmentStarts[segment], segmentStarts[segment + 1], column, p);
        }
        """

    private struct Params {
        var rows: UInt32
        var columns: UInt32
        var segments: UInt32
        var maxRatio: Float
        var maxDistance: Float
    }

    let options: Options
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let columnsPipeline: any MTLComputePipelineState
    private let segmentsPipeline: any MTLComputePipelineState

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
        columnsPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "bestInColumns")!)
        segmentsPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "bestInColumnSegments")!)
    }

    /// Matches every pair of images. `progress` gets the share of pairs done.
    func matchExhaustive(
        _ images: [ColmapDatabase.Descriptors], progress: (Double) -> Void = { _ in }
    ) throws -> [PairMatches] {
        try match(images, partners: images.indices.map { Array(($0 + 1)..<images.count) }, progress: progress)
    }

    /// Matches image `a` with every image in `partners[a]` (ascending indices, without `a`).
    /// `progress` gets the share of pairs done.
    func match(
        _ images: [ColmapDatabase.Descriptors], partners: [[Int]], progress: (Double) -> Void = { _ in }
    ) throws -> [PairMatches] {
        precondition(partners.count == images.count)
        let dimension = ColmapDatabase.siftDimension
        let starts = images.reduce(into: [0]) { $0.append($0.last! + $1.count) }
        let totalRows = starts.last!
        guard totalRows > 0 else { return [] }

        // All descriptors as float rows, in image order, so runs of consecutive images are contiguous.
        guard let all = device.makeBuffer(length: totalRows * dimension * 4, options: .storageModeShared) else {
            throw GPUMatcherError.allocationFailed
        }
        let floats = all.contents().bindMemory(to: Float.self, capacity: totalRows * dimension)
        for (image, start) in zip(images, starts) where !image.values.isEmpty {
            vDSP_vfltu8(image.values, 1, floats + start * dimension, 1, vDSP_Length(image.values.count))
        }
        let largestPair = partners.indices.map { a in
            images[a].count * (partners[a].map { images[$0].count }.max() ?? 0)
        }.max() ?? 0
        let maxElements = max(options.maxMatrixElements, largestPair)
        guard let forward = device.makeBuffer(length: maxElements * 4, options: .storageModePrivate),
              let backward = device.makeBuffer(length: maxElements * 4, options: .storageModePrivate)
        else { throw GPUMatcherError.allocationFailed }

        var results: [PairMatches] = []
        let totalPairs = Double(partners.reduce(0) { $0 + $1.count })
        var pairsDone = 0
        for a in images.indices {
            try Task.checkCancellation()
            defer {
                pairsDone += partners[a].count
                progress(totalPairs > 0 ? Double(pairsDone) / totalPairs : 1)
            }
            let rows = images[a].count
            let list = partners[a]
            guard rows > 0 else { continue }
            // Runs of consecutive partners, in blocks whose similarity matrix fits the buffers.
            var first = 0
            while first < list.count {
                var last = first
                while last + 1 < list.count, list[last + 1] == list[last] + 1,
                      rows * (starts[list[last + 1] + 1] - starts[list[first]]) <= maxElements { last += 1 }
                results += try matchBlock(
                    a: a, others: list[first]...list[last], images: images, starts: starts, all: all,
                    forward: forward, backward: backward)
                first = last + 1
            }
        }
        return results
    }

    private func matchBlock(
        a: Int, others: ClosedRange<Int>, images: [ColmapDatabase.Descriptors], starts: [Int],
        all: any MTLBuffer, forward: any MTLBuffer, backward: any MTLBuffer
    ) throws -> [PairMatches] {
        let dimension = ColmapDatabase.siftDimension
        let rowBytes = dimension * 4
        let rows = images[a].count
        let otherStart = starts[others.lowerBound]
        let columns = starts[others.upperBound + 1] - otherStart
        guard columns > 0 else { return [] }
        let segmentStarts = others.map { UInt32(starts[$0] - otherStart) } + [UInt32(columns)]

        guard let commands = queue.makeCommandBuffer(),
              let bestForB = device.makeBuffer(length: columns * 4, options: .storageModeShared),
              let bestForA = device.makeBuffer(length: others.count * rows * 4, options: .storageModeShared),
              let segmentsBuffer = device.makeBuffer(
                bytes: segmentStarts, length: segmentStarts.count * 4, options: .storageModeShared)
        else { throw GPUMatcherError.allocationFailed }

        let left = MPSMatrix(
            buffer: all, offset: starts[a] * rowBytes,
            descriptor: MPSMatrixDescriptor(rows: rows, columns: dimension, rowBytes: rowBytes, dataType: .float32))
        let right = MPSMatrix(
            buffer: all, offset: otherStart * rowBytes,
            descriptor: MPSMatrixDescriptor(rows: columns, columns: dimension, rowBytes: rowBytes, dataType: .float32))
        // forward = A · Bᵀ (rows × columns), backward = B · Aᵀ (columns × rows).
        let forwardMatrix = MPSMatrix(
            buffer: forward,
            descriptor: MPSMatrixDescriptor(rows: rows, columns: columns, rowBytes: columns * 4, dataType: .float32))
        let backwardMatrix = MPSMatrix(
            buffer: backward,
            descriptor: MPSMatrixDescriptor(rows: columns, columns: rows, rowBytes: rows * 4, dataType: .float32))
        MPSMatrixMultiplication(
            device: device, transposeLeft: false, transposeRight: true, resultRows: rows, resultColumns: columns,
            interiorColumns: dimension, alpha: 1, beta: 0
        ).encode(commandBuffer: commands, leftMatrix: left, rightMatrix: right, resultMatrix: forwardMatrix)
        MPSMatrixMultiplication(
            device: device, transposeLeft: false, transposeRight: true, resultRows: columns, resultColumns: rows,
            interiorColumns: dimension, alpha: 1, beta: 0
        ).encode(commandBuffer: commands, leftMatrix: right, rightMatrix: left, resultMatrix: backwardMatrix)

        guard let encoder = commands.makeComputeCommandEncoder() else { throw GPUMatcherError.allocationFailed }
        // Best feature of A for every feature of the B block: columns of `forward`.
        var params = Params(
            rows: UInt32(rows), columns: UInt32(columns), segments: 1,
            maxRatio: options.maxRatio, maxDistance: options.maxDistance)
        encoder.setComputePipelineState(columnsPipeline)
        encoder.setBuffer(forward, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        encoder.setBuffer(bestForB, offset: 0, index: 2)
        encoder.dispatchThreads(
            MTLSize(width: columns, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(256, columnsPipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        // Best feature of each B image for every feature of A: columns of `backward`, per image.
        params = Params(
            rows: UInt32(columns), columns: UInt32(rows), segments: UInt32(others.count),
            maxRatio: options.maxRatio, maxDistance: options.maxDistance)
        encoder.setComputePipelineState(segmentsPipeline)
        encoder.setBuffer(backward, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        encoder.setBuffer(segmentsBuffer, offset: 0, index: 2)
        encoder.setBuffer(bestForA, offset: 0, index: 3)
        encoder.dispatchThreads(
            MTLSize(width: rows, height: others.count, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(256, segmentsPipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw GPUMatcherError.commandFailed(error.localizedDescription) }

        // Mutual check: a feature of A and its best in B must pick each other.
        let forB = bestForB.contents().bindMemory(to: Int32.self, capacity: columns)
        let forA = bestForA.contents().bindMemory(to: Int32.self, capacity: others.count * rows)
        var results: [PairMatches] = []
        for (segment, b) in others.enumerated() {
            let offset = Int(segmentStarts[segment])
            var matches: [SIMD2<UInt32>] = []
            for i in 0..<rows {
                let j = Int(forA[segment * rows + i])
                if j >= 0, forB[offset + j] == Int32(i) { matches.append(SIMD2(UInt32(i), UInt32(j))) }
            }
            if matches.count >= max(options.minMatches, 1) {
                results.append(PairMatches(a: images[a].imageID, b: images[b].imageID, matches: matches))
            }
        }
        return results
    }
}
