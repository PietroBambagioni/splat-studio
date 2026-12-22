import Accelerate
import Foundation
import Metal

/// Prototype: descriptor products and running top-2 in one kernel, without a similarity matrix.
/// Pass 1 finds the best row of B for every row of A; pass 2 runs the same kernel only for the
/// rows of B that pass 1 chose, against all of A. A match is mutual if both agree, as in GPUMatcher.
final class FusedMatcher {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Item { uint rows; uint count; uint otherStart; uint otherCount; };
        struct Params { float maxRatio; float maxDistance; };

        static bool passes(float best, float second, constant Params& p) {
            const float inverseSquaredNorm = 1.0f / (512.0f * 512.0f);
            float bestAngle = acos(min(best * inverseSquaredNorm, 1.0f));
            float secondAngle = acos(min(second * inverseSquaredNorm, 1.0f));
            return best > 0.0f && bestAngle <= p.maxDistance && bestAngle < p.maxRatio * secondAngle;
        }

        // One threadgroup of one 32-wide SIMD group per item: up to 32 query rows against a whole image.
        kernel void top2(device const float* descriptors [[buffer(0)]],
                         constant Params& p [[buffer(1)]],
                         device const Item* items [[buffer(2)]],
                         device const uint* queryRows [[buffer(3)]],
                         device int* result [[buffer(4)]],
                         uint item [[threadgroup_position_in_grid]],
                         uint t [[thread_index_in_simdgroup]],
                         threadgroup float* query [[threadgroup(0)]],
                         threadgroup float* dots [[threadgroup(1)]]) {
            const Item w = items[item];
            // Thread t gathers query row t; missing rows are zero and never win.
            const bool live = t < w.count;
            const uint row = live ? queryRows[w.rows + t] : 0;
            for (uint d = 0; d < 128; ++d) query[t * 128 + d] = live ? descriptors[(ulong)row * 128 + d] : 0.0f;
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float best = 0.0f, second = 0.0f;
            int index = -1;
            device const float* other = descriptors + (ulong)w.otherStart * 128;
            for (uint base = 0; base < w.otherCount; base += 32) {  // images are zero-padded to 32 rows
                simdgroup_float8x8 c[4][4];
                _Pragma("clang loop unroll(full)") for (uint i = 0; i < 4; ++i) { _Pragma("clang loop unroll(full)") for (uint j = 0; j < 4; ++j) c[i][j] = simdgroup_float8x8(0.0f); }
                for (uint k = 0; k < 128; k += 8) {
                    simdgroup_float8x8 a[4], b[4];
                    _Pragma("clang loop unroll(full)") for (uint i = 0; i < 4; ++i) {
                        simdgroup_load(a[i], query + i * 8 * 128 + k, 128);
                        simdgroup_load(b[i], other + (base + i * 8) * 128 + k, 128, ulong2(0), true);
                    }
                    _Pragma("clang loop unroll(full)") for (uint i = 0; i < 4; ++i) { _Pragma("clang loop unroll(full)") for (uint j = 0; j < 4; ++j)
                        simdgroup_multiply_accumulate(c[i][j], a[i], b[j], c[i][j]); }
                }
                _Pragma("clang loop unroll(full)") for (uint i = 0; i < 4; ++i) { _Pragma("clang loop unroll(full)") for (uint j = 0; j < 4; ++j)
                    simdgroup_store(c[i][j], dots + i * 8 * 32 + j * 8, 32); }
                simdgroup_barrier(mem_flags::mem_threadgroup);
                for (uint j = 0; j < 32; ++j) {
                    const float v = dots[t * 32 + j];
                    const bool better = v > best;
                    second = better ? best : max(second, v);
                    index = better ? int(base + j) : index;
                    best = better ? v : best;
                }
                simdgroup_barrier(mem_flags::mem_threadgroup);
            }
            result[item * 32 + t] = live && passes(best, second, p) ? index : -1;
        }
        """

    struct Item { var rows, count, otherStart, otherCount: UInt32 }
    struct Params { var maxRatio: Float = 0.8; var maxDistance: Float = 0.7 }

    let device = MTLCreateSystemDefaultDevice()!
    let queue: any MTLCommandQueue
    let pipeline: any MTLComputePipelineState
    let minMatches: Int
    var gpuSeconds = 0.0
    private var firstRows = 0, secondRows = 0
    var secondShare: Double { Double(secondRows) / Double(max(firstRows, 1)) }

    init(minMatches: Int = 15) throws {
        self.minMatches = minMatches
        queue = device.makeCommandQueue()!
        let options = MTLCompileOptions()
        options.mathMode = .safe
        pipeline = try device.makeComputePipelineState(
            function: device.makeLibrary(source: Self.source, options: options).makeFunction(name: "top2")!)
        precondition(pipeline.threadExecutionWidth == 32)
    }

    private struct Run { let commands: any MTLCommandBuffer; let result: any MTLBuffer }

    private func dispatch(_ items: [Item], rows: any MTLBuffer, all: any MTLBuffer) -> Run? {
        guard !items.isEmpty else { return nil }
        let commands = queue.makeCommandBuffer()!, encoder = commands.makeComputeCommandEncoder()!
        let result = device.makeBuffer(length: items.count * 128, options: .storageModeShared)!
        var params = Params()
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(all, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        encoder.setBuffer(device.makeBuffer(bytes: items, length: items.count * 16, options: .storageModeShared)!, offset: 0, index: 2)
        encoder.setBuffer(rows, offset: 0, index: 3)
        encoder.setBuffer(result, offset: 0, index: 4)
        encoder.setThreadgroupMemoryLength(32 * 128 * 4, index: 0)
        encoder.setThreadgroupMemoryLength(32 * 32 * 4, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: items.count, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        return Run(commands: commands, result: result)
    }

    private func wait(_ run: Run?) -> UnsafeMutablePointer<Int32>? {
        guard let run else { return nil }
        run.commands.waitUntilCompleted()
        precondition(run.commands.error == nil, "\(run.commands.error!)")
        gpuSeconds += run.commands.gpuEndTime - run.commands.gpuStartTime
        return run.result.contents().bindMemory(to: Int32.self, capacity: run.result.length / 4)
    }

    func match(_ images: [ColmapDatabase.Descriptors], partners: [[Int]], productsPerBatch: Int = 1_500_000_000) throws -> [GPUMatcher.PairMatches] {
        // Zero-padded to 32 rows per image, so tiles never cross images.
        let starts = images.reduce(into: [0]) { $0.append($0.last! + ($1.count + 31) / 32 * 32) }
        let all = device.makeBuffer(length: max(starts.last!, 1) * 512, options: .storageModeShared)!
        let floats = all.contents().bindMemory(to: Float.self, capacity: starts.last! * 128)
        for (image, start) in zip(images, starts) where !image.values.isEmpty {
            vDSP_vfltu8(image.values, 1, floats + start * 128, 1, vDSP_Length(image.values.count))
        }
        let identity = device.makeBuffer(length: max(starts.last!, 1) * 4, options: .storageModeShared)!
        let ids = identity.contents().bindMemory(to: UInt32.self, capacity: starts.last!)
        for i in 0..<starts.last! { ids[i] = UInt32(i) }

        // Batches of pairs with a bounded amount of work each.
        var batches: [[(Int, Int)]] = [[]]
        var work = 0
        for a in images.indices {
            for b in partners[a] where images[a].count > 0 && images[b].count > 0 {
                if work > productsPerBatch { batches.append([]); work = 0 }
                batches[batches.count - 1].append((a, b))
                work += images[a].count * images[b].count
            }
        }
        func first(_ batch: [(Int, Int)]) -> Run? {
            var items: [Item] = []
            for (a, b) in batch {
                for row in stride(from: 0, to: images[a].count, by: 32) {
                    items.append(Item(rows: UInt32(starts[a] + row), count: UInt32(min(32, images[a].count - row)),
                                      otherStart: UInt32(starts[b]), otherCount: UInt32(images[b].count)))
                }
                firstRows += images[a].count
            }
            return dispatch(items, rows: identity, all: all)
        }
        struct Second { var run: Run?; var pairs: [(Int, Int)]; var candidates: [[SIMD2<UInt32>]] }
        func second(_ batch: [(Int, Int)], _ forward: UnsafeMutablePointer<Int32>?) -> Second {
            var items: [Item] = [], rows: [UInt32] = [], candidates: [[SIMD2<UInt32>]] = [], kept: [(Int, Int)] = []
            var offset = 0
            for (a, b) in batch {
                let n = images[a].count
                var list: [SIMD2<UInt32>] = []
                for i in 0..<n where forward![offset + i] >= 0 { list.append(SIMD2(UInt32(i), UInt32(forward![offset + i]))) }
                offset += (n + 31) / 32 * 32
                guard list.count >= max(minMatches, 1) else { continue }  // too few already: the pair is dropped
                for start in stride(from: 0, to: list.count, by: 32) {
                    let chunk = list[start..<min(start + 32, list.count)]
                    items.append(Item(rows: UInt32(rows.count), count: UInt32(chunk.count),
                                      otherStart: UInt32(starts[a]), otherCount: UInt32(n)))
                    rows += chunk.map { UInt32(starts[b]) + $0.y }
                }
                secondRows += list.count
                kept.append((a, b)); candidates.append(list)
            }
            let buffer = rows.isEmpty ? identity : device.makeBuffer(bytes: rows, length: rows.count * 4, options: .storageModeShared)!
            return Second(run: dispatch(items, rows: buffer, all: all), pairs: kept, candidates: candidates)
        }
        var results: [GPUMatcher.PairMatches] = []
        func collect(_ s: Second) {
            guard let backward = wait(s.run) else { return }
            var offset = 0
            for ((a, b), list) in zip(s.pairs, s.candidates) {
                var matches: [SIMD2<UInt32>] = []
                for (k, m) in list.enumerated() where backward[offset + k] == Int32(m.x) { matches.append(m) }
                offset += (list.count + 31) / 32 * 32
                if matches.count >= max(minMatches, 1) {
                    results.append(.init(a: images[a].imageID, b: images[b].imageID, matches: matches))
                }
            }
        }
        // Pass 1 of the next batch runs while the CPU prepares pass 2 of this one.
        var next = first(batches[0]), pending: Second?
        for n in batches.indices {
            let current = next
            next = n + 1 < batches.count ? first(batches[n + 1]) : nil
            let forward = wait(current)
            let s = forward == nil ? nil : second(batches[n], forward)
            if let p = pending { collect(p) }
            pending = s
        }
        if let p = pending { collect(p) }
        return results
    }
}
