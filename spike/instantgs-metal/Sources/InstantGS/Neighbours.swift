import Foundation
import simd

/// Mean of the squared distances from each point to its three nearest ones, with a k-d tree.
func meanSquaredNeighbourDistance(_ points: [SIMD3<Float>]) -> [Float] {
    var order = Array(0..<points.count)
    let leaf = 12
    order.withUnsafeMutableBufferPointer { order in
        // The nodes are ranges of `order`, split at their middle by the axis of the largest side of the box.
        func build(_ low: Int, _ high: Int, _ depth: Int) {
            guard high - low > leaf else { return }
            var a = points[order[low]], b = a
            for i in low..<high { a = simd_min(a, points[order[i]]); b = simd_max(b, points[order[i]]) }
            let side = b - a, axis = side.x >= side.y && side.x >= side.z ? 0 : side.y >= side.z ? 1 : 2, middle = (low + high) / 2
            var l = low, r = high - 1
            while l < r {
                let pivot = points[order[(l + r) / 2]][axis]
                var i = l, j = r
                while i <= j {
                    while points[order[i]][axis] < pivot { i += 1 }
                    while points[order[j]][axis] > pivot { j -= 1 }
                    if i <= j { order.swapAt(i, j); i += 1; j -= 1 }
                }
                if middle <= j { r = j } else if middle >= i { l = i } else { break }
            }
            build(low, middle, depth + 1)
            build(middle, high, depth + 1)
        }
        build(0, order.count, 0)
    }
    // The boxes, by the same recursion.
    struct Node { var low, high: SIMD3<Float>; var first, last, right: Int }
    var nodes: [Node] = []
    @discardableResult func box(_ low: Int, _ high: Int) -> Int {
        let index = nodes.count
        nodes.append(Node(low: .zero, high: .zero, first: low, last: high, right: -1))
        if high - low > leaf {
            let middle = (low + high) / 2, left = box(low, middle), right = box(middle, high)
            nodes[index].right = right
            nodes[index].low = simd_min(nodes[left].low, nodes[right].low)
            nodes[index].high = simd_max(nodes[left].high, nodes[right].high)
        } else {
            var a = points[order[low]], b = a
            for i in low..<high { a = simd_min(a, points[order[i]]); b = simd_max(b, points[order[i]]) }
            nodes[index].low = a
            nodes[index].high = b
        }
        return index
    }
    box(0, order.count)
    let tree = nodes, sorted = order
    var result = [Float](repeating: 0, count: points.count)
    result.withUnsafeMutableBufferPointer { out in
        nonisolated(unsafe) let out = out
        parallel(points.count) { range in
            var stack: [Int] = []
            for index in range {
                let p = points[index]
                var best = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
                stack.append(0)
                while let at = stack.popLast() {
                    let node = tree[at]
                    guard simd_distance_squared(simd_clamp(p, node.low, node.high), p) < best.z else { continue }
                    if node.right < 0 {
                        for k in node.first..<node.last where sorted[k] != index {
                            let d = simd_distance_squared(points[sorted[k]], p)
                            if d < best.x { best = SIMD3(d, best.x, best.y) } else if d < best.y { best = SIMD3(best.x, d, best.y) } else if d < best.z { best.z = d }
                        }
                    } else {
                        let left = at + 1, nearLeft = simd_distance_squared(simd_clamp(p, tree[left].low, tree[left].high), p)
                            <= simd_distance_squared(simd_clamp(p, tree[node.right].low, tree[node.right].high), p)
                        stack.append(nearLeft ? node.right : left)
                        stack.append(nearLeft ? left : node.right)
                    }
                }
                out[index] = (best.x + best.y + best.z) / 3
            }
        }
    }
    return result
}

/// What `body` appends for the ranges that cover 0..<count, in their order, found on all cores.
func collected<T: Sendable>(_ count: Int, grain: Int = 16384, _ body: @Sendable (Range<Int>, inout [T]) -> Void) -> [T] {
    var parts = [[T]](repeating: [], count: (count + grain - 1) / grain)
    parts.withUnsafeMutableBufferPointer { parts in
        nonisolated(unsafe) let parts = parts
        parallel(count, grain: grain) { body($0, &parts[$0.lowerBound / grain]) }
    }
    var starts = [0]
    for part in parts { starts.append(starts.last! + part.count) }
    let offsets = starts, pieces = parts
    return [T](unsafeUninitializedCapacity: offsets.last!) { buffer, count in
        nonisolated(unsafe) let buffer = buffer
        parallel(pieces.count, grain: 1) { range in
            for i in range where !pieces[i].isEmpty { (buffer.baseAddress! + offsets[i]).initialize(from: pieces[i], count: pieces[i].count) }
        }
        count = offsets.last!
    }
}

/// The value that would be at `rank` with the values in rising order; it moves them.
func select(_ values: inout [Float], rank: Int) -> Float {
    values.withUnsafeMutableBufferPointer { v in
        var low = 0, high = v.count - 1
        while low < high {
            let pivot = v[(low + high) / 2]
            var i = low, j = high
            while i <= j {
                while v[i] < pivot { i += 1 }
                while v[j] > pivot { j -= 1 }
                if i <= j { v.swapAt(i, j); i += 1; j -= 1 }
            }
            if rank <= j { high = j } else if rank >= i { low = i } else { break }
        }
        return v[rank]
    }
}

/// Runs `body` on ranges that cover 0..<count, on all cores.
func parallel(_ count: Int, grain: Int = 8192, _ body: @Sendable (Range<Int>) -> Void) {
    let pieces = (count + grain - 1) / grain
    DispatchQueue.concurrentPerform(iterations: pieces) { body($0 * grain..<min(($0 + 1) * grain, count)) }
}
