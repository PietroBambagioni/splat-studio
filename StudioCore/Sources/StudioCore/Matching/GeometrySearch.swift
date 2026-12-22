import Foundation
import Metal
import simd

/// Random sampling for two-view geometry on the GPU: for each pair of images, thousands of
/// fundamental matrices from 7 matches and homographies from 4, each scored on the pair's matches.
/// Single precision is enough here, as the best ones are only starting points: `GeometricVerifier`
/// refines them in double precision.
///
/// COLMAP samples with 5- and 6-point solvers, whose elimination templates and high-degree polynomials
/// need double precision, which Apple GPUs do not have. The 7-point solver is a 7×9 elimination and
/// a cubic, and every model COLMAP fits is also a fundamental matrix.
final class GeometrySearch {
    /// The matches of a pair, and the samples to draw for it.
    struct Problem {
        /// Drives the random samples, so a pair always gets the same ones.
        let seed: UInt32
        /// (x1, y1, x2, y2) in pixels.
        let points: [SIMD4<Float>]
    }

    struct Candidate {
        /// COLMAP's MSAC score, the sum of min(squared error, max error²), as a share of its maximum.
        let score: Float
        /// In pixels.
        let matrix: double3x3
    }

    struct Candidates {
        /// Best first.
        var fundamentals: [Candidate]
        var homographies: [Candidate]
    }

    /// A batch at work on the GPU.
    struct Batch {
        fileprivate let commands: any MTLCommandBuffer
        fileprivate let results: any MTLBuffer
        fileprivate let frames: [Frame]
    }

    /// The coordinates a pair is solved in: q = (x - center) · scale, one scale for both images so that
    /// errors only change unit.
    fileprivate struct Frame { let center: SIMD4<Float>; let scale: Float }

    /// Trials per pair, in groups of 32 of which only the best is returned.
    static let fundamentalGroups = 128
    static let homographyGroups = 16
    /// Matches a trial is scored on; pairs with more use every n-th.
    private static let scoredMatches: UInt32 = 512

    private static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Pair { uint first; uint count; float limit; uint seed; uint step; };

        // PCG hash (Jarzynski and Olano, "Hash Functions for GPU Rendering", 2020).
        static uint pcg(uint v) {
            uint state = v * 747796405u + 2891336453u;
            uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
            return (word >> 22u) ^ word;
        }

        template <uint N>
        static void draw(thread uint* picks, uint count, thread uint& state) {
            for (uint i = 0; i < N; ++i) {
                bool repeated = true;
                while (repeated) {
                    state = pcg(state);
                    picks[i] = state % count;
                    repeated = false;
                    for (uint j = 0; j < i; ++j) repeated = repeated || picks[j] == picks[i];
                }
            }
        }

        static float det(float3x3 m) { return dot(m[0], cross(m[1], m[2])); }

        // Real roots of ax³ + bx² + cx + d.
        static uint cubic(float a, float b, float c, float d, thread float* roots) {
            b /= a; c /= a; d /= a;
            const float q = (b * b - 3 * c) / 9, r = (2 * b * b * b - 9 * b * c + 27 * d) / 54;
            const float q3 = q * q * q;
            if (r * r < q3) {
                const float angle = acos(clamp(r / sqrt(q3), -1.0f, 1.0f)), size = -2 * sqrt(q);
                for (int k = 0; k < 3; ++k) roots[k] = size * cos((angle + 2 * M_PI_F * float(k - 1)) / 3) - b / 3;
                return 3;
            }
            const float s = -sign(r) * pow(abs(r) + sqrt(max(r * r - q3, 0.0f)), 1.0f / 3);
            roots[0] = s + (s == 0 ? 0 : q / s) - b / 3;
            return 1;
        }

        // The best trial of the group writes its score and matrix, column-major.
        static void report(float score, float3x3 m, uint t, device float* out) {
            const uint winner = simd_min(score == simd_min(score) ? t : 32u);
            if (t != winner) return;
            out[0] = score;
            for (uint i = 0; i < 9; ++i) out[1 + i] = m[i / 3][i % 3];
        }

        kernel void fundamentals(device const float4* points [[buffer(0)]], device const Pair* pairs [[buffer(1)]],
                                 device float* out [[buffer(2)]], constant uint& stride [[buffer(3)]],
                                 uint2 group [[threadgroup_position_in_grid]], uint t [[thread_index_in_simdgroup]]) {
            const Pair pair = pairs[group.y];
            device const float4* p = points + pair.first;
            uint state = pcg(pair.seed + pcg(group.x * 32 + t));
            uint picks[7];
            draw<7>(picks, pair.count, state);

            // x2ᵀ F x1 = 0 on the entries of F by columns; reduced to [I | N].
            float m[7][9];
            for (uint i = 0; i < 7; ++i) {
                const float4 q = p[picks[i]];
                const float3 x1 = float3(q.xy, 1), x2 = float3(q.zw, 1);
                for (uint k = 0; k < 9; ++k) m[i][k] = x1[k / 3] * x2[k % 3];
            }
            for (uint c = 0; c < 7; ++c) {
                uint pivot = c;
                for (uint i = c + 1; i < 7; ++i) if (abs(m[i][c]) > abs(m[pivot][c])) pivot = i;
                const float inverse = 1 / m[pivot][c];
                for (uint k = c; k < 9; ++k) {
                    const float value = m[pivot][k] * inverse;
                    m[pivot][k] = m[c][k];
                    m[c][k] = value;
                }
                for (uint i = 0; i < 7; ++i) {
                    if (i == c) continue;
                    const float factor = m[i][c];
                    for (uint k = c; k < 9; ++k) m[i][k] -= factor * m[c][k];
                }
            }
            float n0[9], n1[9];
            for (uint i = 0; i < 7; ++i) { n0[i] = -m[i][7]; n1[i] = -m[i][8]; }
            n0[7] = 1; n0[8] = 0; n1[7] = 0; n1[8] = 1;
            float3x3 f0 = float3x3(n0[0], n0[1], n0[2], n0[3], n0[4], n0[5], n0[6], n0[7], n0[8]);
            float3x3 f1 = float3x3(n1[0], n1[1], n1[2], n1[3], n1[4], n1[5], n1[6], n1[7], n1[8]);
            f0 *= 1 / sqrt(length_squared(f0[0]) + length_squared(f0[1]) + length_squared(f0[2]));
            f1 *= 1 / sqrt(length_squared(f1[0]) + length_squared(f1[1]) + length_squared(f1[2]));

            // det(x f0 + f1) is a cubic, fixed by its values at 0, 1 and -1 and its leading term.
            const float lead = det(f0), zero = det(f1), plus = det(f0 + f1), minus = det(f1 - f0);
            float roots[3];
            const uint rootCount = cubic(lead, (plus + minus) / 2 - zero, (plus - minus) / 2 - lead, zero, roots);
            float best = INFINITY;
            float3x3 bestMatrix = f0;
            for (uint k = 0; k < rootCount; ++k) {
                const float3x3 f = roots[k] * f0 + f1, ft = transpose(f);
                float score = 0;
                uint used = 0;
                for (uint i = 0; i < pair.count; i += pair.step, ++used) {
                    const float4 q = p[i];
                    const float3 line2 = f * float3(q.xy, 1), line1 = ft * float3(q.zw, 1);
                    const float value = dot(float3(q.zw, 1), line2);
                    const float error = value * value / (length_squared(line2.xy) + length_squared(line1.xy));
                    score += error <= pair.limit ? error : pair.limit;  // NaN counts as an outlier
                }
                score /= pair.limit * float(used);
                if (score < best) { best = score; bestMatrix = f; }
            }
            report(best, bestMatrix, t, out + (group.y * stride + group.x) * 10);
        }

        // Columns of the matrix that takes the unit vectors and (1, 1, 1) to the four points.
        static float3x3 basis(float3 a, float3 b, float3 c, float3 d) {
            return float3x3(a * dot(d, cross(b, c)), b * dot(d, cross(c, a)), c * dot(d, cross(a, b)));
        }

        static float3x3 adjugate(float3x3 m) {
            return transpose(float3x3(cross(m[1], m[2]), cross(m[2], m[0]), cross(m[0], m[1])));
        }

        kernel void homographies(device const float4* points [[buffer(0)]], device const Pair* pairs [[buffer(1)]],
                                 device float* out [[buffer(2)]], constant uint2& layout [[buffer(3)]],
                                 uint2 group [[threadgroup_position_in_grid]], uint t [[thread_index_in_simdgroup]]) {
            const Pair pair = pairs[group.y];
            device const float4* p = points + pair.first;
            uint state = pcg(~pair.seed + pcg(group.x * 32 + t));
            uint picks[4];
            draw<4>(picks, pair.count, state);
            const float4 a = p[picks[0]], b = p[picks[1]], c = p[picks[2]], d = p[picks[3]];
            float3x3 h = basis(float3(a.zw, 1), float3(b.zw, 1), float3(c.zw, 1), float3(d.zw, 1))
                * adjugate(basis(float3(a.xy, 1), float3(b.xy, 1), float3(c.xy, 1), float3(d.xy, 1)));
            h *= 1 / sqrt(length_squared(h[0]) + length_squared(h[1]) + length_squared(h[2]));
            float score = 0;
            uint used = 0;
            for (uint i = 0; i < pair.count; i += pair.step, ++used) {
                const float4 q = p[i];
                const float3 y = h * float3(q.xy, 1);
                const float error = length_squared(q.zw - y.xy / y.z);
                score += error <= pair.limit ? error : pair.limit;
            }
            report(score / (pair.limit * float(used)), h, t, out + (group.y * layout.x + layout.y + group.x) * 10);
        }
        """

    private struct Pair { var first, count: UInt32; var limit: Float; var seed, step: UInt32 }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let fundamentalsPipeline: any MTLComputePipelineState
    private let homographiesPipeline: any MTLComputePipelineState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw GPUMatcherError.noDevice
        }
        let options = MTLCompileOptions()
        options.mathMode = .safe  // the scores rely on NaN comparisons
        let library = try device.makeLibrary(source: Self.source, options: options)
        self.device = device
        self.queue = queue
        fundamentalsPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "fundamentals")!)
        homographiesPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "homographies")!)
    }

    /// Starts the search on `problems`, each with at least 7 matches. `maxError` is in pixels.
    func start(_ problems: [Problem], maxError: Float) throws -> Batch {
        var frames: [Frame] = [], pairs: [Pair] = [], points: [SIMD4<Float>] = []
        points.reserveCapacity(problems.reduce(0) { $0 + $1.points.count })
        for problem in problems {
            let count = Float(problem.points.count)
            let center = problem.points.reduce(.zero, +) / count
            let spread = problem.points.reduce(into: SIMD2<Float>.zero) { sums, p in
                let d = p - center
                sums += SIMD2(simd_length(SIMD2(d.x, d.y)), simd_length(SIMD2(d.z, d.w)))
            }
            let scale = Float(2).squareRoot() * count / max(spread.x, spread.y, 1e-3)
            pairs.append(Pair(
                first: UInt32(points.count), count: UInt32(problem.points.count), limit: maxError * maxError * scale * scale,
                seed: problem.seed, step: (UInt32(problem.points.count) + Self.scoredMatches - 1) / Self.scoredMatches))
            frames.append(Frame(center: center, scale: scale))
            points += problem.points.map { ($0 - center) * scale }
        }
        let groups = Self.fundamentalGroups + Self.homographyGroups
        guard let pointBuffer = device.makeBuffer(bytes: points, length: points.count * 16, options: .storageModeShared),
              let pairBuffer = device.makeBuffer(
                bytes: pairs, length: pairs.count * MemoryLayout<Pair>.stride, options: .storageModeShared),
              let results = device.makeBuffer(length: pairs.count * groups * 40, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder(dispatchType: .concurrent)
        else { throw GPUMatcherError.allocationFailed }
        encoder.setBuffer(pointBuffer, offset: 0, index: 0)
        encoder.setBuffer(pairBuffer, offset: 0, index: 1)
        encoder.setBuffer(results, offset: 0, index: 2)
        var layout = SIMD2(UInt32(groups), UInt32(Self.fundamentalGroups))
        encoder.setBytes(&layout, length: 8, index: 3)
        let group = MTLSize(width: 32, height: 1, depth: 1)
        encoder.setComputePipelineState(fundamentalsPipeline)
        encoder.dispatchThreadgroups(
            MTLSize(width: Self.fundamentalGroups, height: pairs.count, depth: 1), threadsPerThreadgroup: group)
        encoder.setComputePipelineState(homographiesPipeline)
        encoder.dispatchThreadgroups(
            MTLSize(width: Self.homographyGroups, height: pairs.count, depth: 1), threadsPerThreadgroup: group)
        encoder.endEncoding()
        commands.commit()
        return Batch(commands: commands, results: results, frames: frames)
    }

    /// Waits for a batch and returns the candidates of its problems, in their order.
    func finish(_ batch: Batch) throws -> [Candidates] {
        batch.commands.waitUntilCompleted()
        if let error = batch.commands.error { throw GPUMatcherError.commandFailed(error.localizedDescription) }
        let groups = Self.fundamentalGroups + Self.homographyGroups
        let values = batch.results.contents().bindMemory(to: Float.self, capacity: batch.frames.count * groups * 10)
        return batch.frames.enumerated().map { index, frame in
            // q = T x with T = scale · (x - center): F = T2ᵀ Fq T1, H = T2⁻¹ Hq T1.
            let s = Double(frame.scale), c = SIMD4<Double>(frame.center)
            func normalization(_ x: Double, _ y: Double) -> double3x3 {
                double3x3(columns: (SIMD3(s, 0, 0), SIMD3(0, s, 0), SIMD3(-s * x, -s * y, 1)))
            }
            let first = normalization(c.x, c.y), second = normalization(c.z, c.w)
            func best(_ range: Range<Int>, left: double3x3) -> [Candidate] {
                let start = values + index * groups * 10
                return range.filter { start[$0 * 10] < 1 }.sorted { start[$0 * 10] < start[$1 * 10] }.prefix(16).map { group in
                    let v = (1...9).map { Double(start[group * 10 + $0]) }
                    let m = double3x3(columns: (SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])))
                    return Candidate(score: start[group * 10], matrix: left * m * first)
                }
            }
            return Candidates(
                fundamentals: best(0..<Self.fundamentalGroups, left: second.transpose),
                homographies: best(Self.fundamentalGroups..<groups, left: second.inverse))
        }
    }
}
