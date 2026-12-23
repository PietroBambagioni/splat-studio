import Foundation
import Metal
import simd

/// A buffer of values that the CPU and the GPU share.
struct Shared<T> {
    let buffer: any MTLBuffer
    let values: UnsafeMutableBufferPointer<T>
    init(_ device: any MTLDevice, _ count: Int) {
        buffer = device.makeBuffer(length: max(count, 1) * MemoryLayout<T>.stride, options: [.storageModeShared, .hazardTrackingModeTracked])!
        values = UnsafeMutableBufferPointer(start: buffer.contents().bindMemory(to: T.self, capacity: max(count, 1)), count: max(count, 1))
    }
}

struct Statistics { var gradient: Float = 0, absolute: Float = 0, views: UInt32 = 0, seen: UInt32 = 0 }
struct DetailCounts { var views: UInt16 = 0, high: UInt16 = 0, low: UInt16 = 0, split: (UInt16, UInt16, UInt16) = (0, 0, 0) }
struct ProbeCount { var seen: UInt16 = 0, high: UInt16 = 0 }

/// The splats: for each one the parameters, the moments of Adam and what density control has seen, as rows of floats.
final class Splats: @unchecked Sendable {
    /// Floats in a row of the parameters and of the first moments, then of the second moments.
    static let widths = [3, 3, 4, 1, 3, 45], secondWidths = [3, 3, 4, 1, 1, 15]
    enum Group: Int { case position, scale, rotation, opacity, base, rest }

    let capacity: Int
    var count = 0
    let parameters, first, second: [Shared<Float>]
    let statistics: Shared<Statistics>, details: Shared<DetailCounts>, probes: Shared<ProbeCount>, probeLoss: Shared<Float>
    /// Iteration of the last reset of the moments of each splat.
    var momentStart: [Int32]

    init(_ device: any MTLDevice, capacity: Int) {
        self.capacity = capacity
        parameters = Self.widths.map { Shared(device, $0 * capacity) }
        first = Self.widths.map { Shared(device, $0 * capacity) }
        second = Self.secondWidths.map { Shared(device, $0 * capacity) }
        statistics = Shared(device, capacity)
        details = Shared(device, capacity)
        probes = Shared(device, 27 * capacity)
        probeLoss = Shared(device, 27 * capacity)
        momentStart = Array(repeating: 0, count: capacity)
    }

    subscript(_ group: Group) -> UnsafeMutableBufferPointer<Float> { parameters[group.rawValue].values }
    func position(_ i: Int) -> SIMD3<Float> { let p = self[.position]; return SIMD3(p[3 * i], p[3 * i + 1], p[3 * i + 2]) }

    /// One splat for each point, plus a thin 16x16 grid on each side of the box around them, for what has no points.
    /// `outside`: the share of the points on each side of each axis that the box leaves out.
    func start(points: [SIMD3<Float>], colors: [SIMD3<Float>], outside: Double = 0) {
        let distances = meanSquaredNeighbourDistance(points)
        count = points.count
        for i in points.indices {
            let scale = log(max(distances[i], 1e-7).squareRoot())
            set(i, points[i], scale, (colors[i] - 0.5) / 0.28209479177387814, opacity: 0.2)
        }
        var low = SIMD3<Float>(), high = low
        for k in 0..<3 {
            let sorted = points.map { $0[k] }.sorted(), left = Int(Double(sorted.count - 1) * outside)
            (low[k], high[k]) = (sorted[left], sorted[sorted.count - 1 - left])
        }
        let size = high - low
        let step = (size.x + size.y + size.z) / 3 / 16
        for axis in 0..<3 { for side in 0..<2 { for cell in 0..<256 {
            let a = axis == 0 ? 1 : 0, b = axis == 2 ? 1 : 2
            var p = SIMD3<Float>()
            p[axis] = side == 1 ? high[axis] : low[axis]
            p[a] = low[a] + size[a] * Float(cell / 16) / 15
            p[b] = low[b] + size[b] * Float(cell % 16) / 15
            set(count, p, log(step), .zero, opacity: 0.05)
            count += 1
        } } }
    }

    private func set(_ i: Int, _ position: SIMD3<Float>, _ logScale: Float, _ base: SIMD3<Float>, opacity: Float) {
        for k in 0..<3 {
            self[.position][3 * i + k] = position[k]
            self[.scale][3 * i + k] = logScale
            self[.base][3 * i + k] = base[k]
        }
        for k in 0..<4 { self[.rotation][4 * i + k] = k == 0 ? 1 : 0 }
        self[.opacity][i] = log(opacity / (1 - opacity))
    }

    func clearMoments(at iteration: Int) {
        for (buffer, width) in zip(first + second, Self.widths + Self.secondWidths) {
            nonisolated(unsafe) let values = buffer.values.baseAddress!
            parallel(count) { memset(values + $0.lowerBound * width, 0, 4 * width * $0.count) }
        }
        for i in 0..<count { momentStart[i] = Int32(iteration) }
    }

    /// The order of the splats along a curve that keeps neighbours close.
    static func mortonOrder(_ points: (Int) -> SIMD3<Float>, count: Int) -> [Int32] {
        guard count > 0 else { return [] }
        var low = points(0), high = low
        for i in 1..<count { let p = points(i); low = simd_min(low, p); high = simd_max(high, p) }
        let scale = 8191 / simd_max(high - low, SIMD3(repeating: 1e-12))
        func spread(_ v: UInt32) -> UInt64 {
            var x = UInt64(v) & 0x1fff
            x = (x | x << 32) & 0x1f00000000ffff; x = (x | x << 16) & 0x1f0000ff0000ff; x = (x | x << 8) & 0x100f00f00f00f00f
            x = (x | x << 4) & 0x10c30c30c30c30c3
            return (x | x << 2) & 0x1249249249249249
        }
        var keys = (0..<count).map { i -> UInt64 in
            let q = SIMD3<UInt32>((points(i) - low) * scale)
            return spread(q.x) | spread(q.y) << 1 | spread(q.z) << 2
        }
        var order = (0..<Int32(count)).map { $0 }, otherKeys = keys, otherOrder = order
        for pass in 0..<3 {
            var starts = [Int](repeating: 0, count: 8193)
            for key in keys { starts[Int(key >> (13 * pass) & 8191) + 1] += 1 }
            for i in 1...8192 { starts[i] += starts[i - 1] }
            for i in 0..<count {
                let digit = Int(keys[i] >> (13 * pass) & 8191)
                otherKeys[starts[digit]] = keys[i]; otherOrder[starts[digit]] = order[i]
                starts[digit] += 1
            }
            swap(&keys, &otherKeys); swap(&order, &otherOrder)
        }
        return order
    }

    /// The PLY of the original 3DGS, which every viewer reads.
    func writePLY(_ url: URL) throws {
        var names = ["x", "y", "z", "nx", "ny", "nz"] + (0..<3).map { "f_dc_\($0)" } + (0..<45).map { "f_rest_\($0)" }
        names += ["opacity"] + (0..<3).map { "scale_\($0)" } + (0..<4).map { "rot_\($0)" }
        var data = Data("ply\nformat binary_little_endian 1.0\nelement vertex \(count)\n\(names.map { "property float \($0)\n" }.joined())end_header\n".utf8)
        var rows = [Float](repeating: 0, count: count * names.count)
        let width = names.count
        rows.withUnsafeMutableBufferPointer { rows in
            nonisolated(unsafe) let rows = rows
            parallel(count) { range in
                for i in range {
                    let row = i * width
                    for k in 0..<3 { rows[row + k] = self[.position][3 * i + k]; rows[row + 6 + k] = self[.base][3 * i + k]; rows[row + 55 + k] = self[.scale][3 * i + k] }
                    for k in 0..<45 { rows[row + 9 + k % 3 * 15 + k / 3] = self[.rest][45 * i + k] }
                    rows[row + 54] = self[.opacity][i]
                    for k in 0..<4 { rows[row + 58 + k] = self[.rotation][4 * i + k] }
                }
            }
        }
        rows.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }
}
