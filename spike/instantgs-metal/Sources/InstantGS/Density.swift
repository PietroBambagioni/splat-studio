import Foundation
import simd

/// Density control on the CPU, on the memory it shares with the GPU. The rules are those of InstantGS's
/// `densification_kernels.cu`; the order of the splats is kept, with the children in the place of their parent.
struct DensityControl {
    var recipe: Recipe
    var extent: Float
    /// Iteration of the last event that cleared all the moments.
    var momentsCleared = 0

    enum Origin { case kept, copy, child(cell: SIMD3<Int32>, parts: SIMD3<Int32>), half(sign: Float) }
    struct Row { var source: Int32; var origin: Origin }

    struct Outcome { var before = 0, after = 0, clones = 0, children = 0, parents = 0, pruned = 0 }

    static func sigmoid(_ x: Float) -> Float { 1 / (1 + exp(-x)) }
    static func logit(_ p: Float) -> Float { log(p / (1 - p)) }

    /// Runs the event of `step` and returns the splats, moved to `spare` when their number or order changes.
    mutating func run(_ step: Recipe.Step, iteration: Int, _ splats: Splats, spare: Splats) throws -> (splats: Splats, outcome: Outcome) {
        var current = splats, other = spare, outcome = Outcome()
        outcome.before = splats.count
        switch step.density {
        case .structure:
            let rows = structureRows(current, iteration: iteration, &outcome)
            try gather(rows, from: current, to: other, keepsHistory: false, iteration: iteration, reorder: true)
            swap(&current, &other)
            for i in 0..<current.count { current[.opacity][i] = Self.logit(min(Self.sigmoid(current[.opacity][i]), 0.8)) }
            momentsCleared = iteration
        case .split:
            let rows = splitRows(current, gated: step.prunes, &outcome)
            try gather(rows, from: current, to: other, keepsHistory: true, iteration: iteration, reorder: false)
            swap(&current, &other)
            for i in 0..<current.count {  // The gradients are counted anew after every event.
                current.statistics.values[i].gradient = 0; current.statistics.values[i].absolute = 0; current.statistics.values[i].views = 0
            }
        case .none: break
        }
        if step.fadesOpacity {
            for i in 0..<current.count { current[.opacity][i] = Self.logit(Self.sigmoid(current[.opacity][i]) * 0.9) }
            current.clearMoments(at: iteration)
            momentsCleared = iteration
        }
        if step.prunes {
            let least = Float(recipe.pruneMinimumOpacity), opacities = current[.opacity]
            let rows = (0..<current.count).filter { Self.sigmoid(opacities[$0]) >= least }.map { Row(source: Int32($0), origin: .kept) }
            if rows.count < current.count {
                outcome.pruned += current.count - rows.count
                try gather(rows, from: current, to: other, keepsHistory: true, iteration: iteration, reorder: false)
                swap(&current, &other)
            }
        }
        outcome.after = current.count
        return (current, outcome)
    }

    // MARK: Splits along a grid, where the photos have more detail than the splat

    private func structureRows(_ splats: Splats, iteration: Int, _ outcome: inout Outcome) -> [Row] {
        let count = splats.count, dense = 0.001 * extent, leastOpacity = Float(recipe.pruneMinimumOpacity)
        var clones = [Bool](repeating: false, count: count), splits = clones, prunes = clones, safe = clones
        for i in 0..<count {
            let s = splats.statistics.values[i], d = splats.details.values[i]
            let gradient = s.views > 0 ? s.gradient / Float(s.views) : 0, absolute = s.views > 0 ? s.absolute / Float(s.views) : 0
            let high = d.views > 0 ? Float(d.high) / Float(d.views) : 0, low = d.views > 0 ? Float(d.low) / Float(d.views) : 0
            let wantsDetail = high > 0.8 && gradient >= 1e-5
            let scales = splats[.scale], largest = exp(max(scales[3 * i], scales[3 * i + 1], scales[3 * i + 2])), counted = d.views > 0
            clones[i] = counted && largest <= dense && (wantsDetail || gradient >= 0.0002)
            splits[i] = counted && largest > dense && (wantsDetail || absolute >= 0.0002)
            prunes[i] = low > 0.8 || s.seen & 1 == 0
            safe[i] = wantsDetail || clones[i] || splits[i]
        }
        // The splats whose loss is least curved in their opacity: Adam's second moment stands for the curvature.
        let budget = min(Int(Double(count) * recipe.prunedFraction), count - 1), beta = Float(recipe.beta2)
        var scores: [(Float, Int32)] = []
        for i in 0..<count where !prunes[i] && !safe[i] {
            let opacity = Self.sigmoid(splats[.opacity][i])
            let steps = max(iteration - max(Int(splats.momentStart[i]), momentsCleared), 1)
            let moment = splats.second[Splats.Group.opacity.rawValue].values[i] / (1 - pow(beta, Float(steps)))
            if opacity >= leastOpacity && moment > 0 { scores.append((moment / max((1 - opacity) * (1 - opacity), 1e-6), Int32(i))) }
        }
        scores.sort { $0.0 < $1.0 }
        for (_, i) in scores.prefix(max(0, min(budget, scores.count - 1))) { prunes[Int(i)] = true }

        var rows: [Row] = []
        rows.reserveCapacity(count * 2)
        for i in 0..<count {
            let opaque = Self.sigmoid(splats[.opacity][i]) >= leastOpacity
            var hasChildren = false
            if splits[i] {
                let d = splats.details.values[i], parts = SIMD3<Int32>(Int32(max(d.split.0, 1)), Int32(max(d.split.1, 1)), Int32(max(d.split.2, 1)))
                let keep = Self.partsWithError(
                    UnsafeBufferPointer(rebasing: splats.probes.values[27 * i..<27 * i + 27]), UnsafeBufferPointer(rebasing: splats.probeLoss.values[27 * i..<27 * i + 27]))
                Self.forEachChild(parts, keep: keep) { cell in
                    hasChildren = true
                    outcome.children += 1
                    if opaque { rows.append(Row(source: Int32(i), origin: .child(cell: cell, parts: parts))) }
                }
                if hasChildren { outcome.parents += 1 }
            }
            if opaque && !prunes[i] && !hasChildren { rows.append(Row(source: Int32(i), origin: .kept)) } else if !hasChildren { outcome.pruned += 1 }
            if clones[i] {
                outcome.clones += 1
                if opaque { rows.append(Row(source: Int32(i), origin: .copy)) }
            }
        }
        return rows
    }

    /// Which of the 27 parts of a splat are worth a child: seen with fine detail, and with an error close to the mean or above.
    static func partsWithError(_ probes: UnsafeBufferPointer<ProbeCount>, _ loss: UnsafeBufferPointer<Float>) -> UInt32 {
        var sum: Float = 0, seen: Float = 0
        for k in 0..<27 where probes[k].seen > 0 { sum += loss[k] / Float(probes[k].seen); seen += 1 }
        let mean = sum / max(seen, 1)
        var keep: UInt32 = 0
        for k in 0..<27 where probes[k].seen > 0 && Float(probes[k].high) / Float(probes[k].seen) > 0.6 {
            if mean <= 1e-12 || loss[k] / Float(probes[k].seen) / mean >= 0.7 { keep |= 1 << UInt32(k) }
        }
        return keep
    }

    /// The cells of a grid of children that fall in the parts to keep. A part holds half of the children of an axis; the one
    /// in the middle takes the odd one.
    static func forEachChild(_ parts: SIMD3<Int32>, keep: UInt32, _ body: (SIMD3<Int32>) -> Void) {
        func part(_ i: Int32, _ n: Int32) -> UInt32 { i < n / 2 ? 0 : i < n / 2 + n % 2 ? 1 : 2 }
        guard keep != 0 else { return }
        for x in 0..<parts.x { for y in 0..<parts.y { for z in 0..<parts.z
            where keep >> (9 * part(x, parts.x) + 3 * part(y, parts.y) + part(z, parts.z)) & 1 == 1 { body(SIMD3(x, y, z)) } } }
    }

    // MARK: Splits in two along the longest axis, where the gradients of the pixels disagree

    private func splitRows(_ splats: Splats, gated: Bool, _ outcome: inout Outcome) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(splats.count * 5 / 4)
        let least = Float(recipe.splitMinimumOpacity), fade = Float(recipe.splitOpacity)
        let scores = (0..<splats.count).map { i -> Float in
            let s = splats.statistics.values[i]
            let gradient = s.views > 0 ? s.gradient / Float(s.views) : 0, absolute = s.views > 0 ? s.absolute / Float(s.views) : 0
            let agreement = min(1, max(0, (gradient + 1e-8) / (absolute + 1e-8)))
            return absolute * (0.8 + 25 * pow(1 - agreement, 15))
        }
        var threshold = Float(recipe.splitThreshold)
        let room = max(0, recipe.maximumSplats - splats.count), wanted = scores.filter { $0 >= threshold }
        if wanted.count > room { threshold = room == 0 ? .infinity : wanted.sorted(by: >)[room - 1] }
        for i in 0..<splats.count {
            let opacity = Self.sigmoid(splats[.opacity][i])
            let splits = scores[i] >= threshold
                && (!gated || opacity * fade >= Float(recipe.pruneMinimumOpacity))
            if splits {
                outcome.parents += 1
                outcome.children += 2
                if opacity * fade >= least { rows += [Row(source: Int32(i), origin: .half(sign: 1)), Row(source: Int32(i), origin: .half(sign: -1))] }
            } else if opacity >= least {
                rows.append(Row(source: Int32(i), origin: .kept))
            } else { outcome.pruned += 1 }
        }
        return rows
    }

    // MARK: Moving the rows

    struct TooMany: Error, CustomStringConvertible { var count, capacity: Int; var description: String { "\(count) splats, room for \(capacity)" } }

    private func gather(_ rows: [Row], from source: Splats, to target: Splats, keepsHistory: Bool, iteration: Int, reorder: Bool) throws {
        guard rows.count <= target.capacity else { throw TooMany(count: rows.count, capacity: target.capacity) }
        target.count = rows.count
        let order = reorder ? Splats.mortonOrder({ source.position(Int(rows[$0].source)) }, count: rows.count) : nil
        let shrink = Float(recipe.splitShrink), offset = Float(recipe.splitOffset), fade = Float(recipe.splitOpacity)
        let alongScale = log(max(1 - shrink, 1e-6)), acrossScale = 0.5 * log(max(1 - shrink * shrink, 1e-6)), power = Float(recipe.structureScalePower)
        target.momentStart.withUnsafeMutableBufferPointer { momentStart in
            nonisolated(unsafe) let momentStart = momentStart
            parallel(rows.count) { range in
                for to in range {
                    let row = rows[order.map { Int($0[to]) } ?? to], from = Int(row.source)
                    for (group, width) in Splats.widths.enumerated() {
                        copy(source.parameters[group], from, target.parameters[group], to, width)
                    }
                    var isNew = false
                    switch row.origin {
                    case .kept: break
                    case .copy: isNew = true
                    case let .child(cell, parts):
                        isNew = true
                        var local = SIMD3<Float>()
                        for k in 0..<3 {
                            let n = Float(parts[k]), logScale = source[.scale][3 * from + k]
                            let place: Float = Float(cell[k]) - (n - 1) / 2
                            local[k] = Float(3.4641016) * place * exp(logScale) / n
                            target[.scale][3 * to + k] = logScale - power * log(n)
                        }
                        move(target, to, by: local)
                    case let .half(sign):
                        isNew = true
                        let s = (0..<3).map { source[.scale][3 * from + $0] }, axis = s[1] > s[0] ? (s[2] > s[1] ? 2 : 1) : (s[2] > s[0] ? 2 : 0)
                        var local = SIMD3<Float>()
                        local[axis] = sign * offset * exp(s[axis])
                        for k in 0..<3 { target[.scale][3 * to + k] = s[k] + (k == axis ? alongScale : acrossScale) }
                        target[.opacity][to] = Self.logit(Self.sigmoid(source[.opacity][from]) * fade)
                        move(target, to, by: local)
                    }
                    let keeps = keepsHistory && !isNew
                    for group in Splats.widths.indices {
                        if keeps {
                            copy(source.first[group], from, target.first[group], to, Splats.widths[group])
                            copy(source.second[group], from, target.second[group], to, Splats.secondWidths[group])
                        } else {
                            zero(target.first[group], to, Splats.widths[group])
                            zero(target.second[group], to, Splats.secondWidths[group])
                        }
                    }
                    momentStart[to] = keeps ? source.momentStart[from] : Int32(iteration)
                    target.statistics.values[to] = keeps ? source.statistics.values[from] : .init()
                    target.details.values[to] = keeps ? source.details.values[from] : .init()
                    if keeps {
                        copy(source.probes, from, target.probes, to, 27)
                        copy(source.probeLoss, from, target.probeLoss, to, 27)
                    } else {
                        zero(target.probes, to, 27)
                        zero(target.probeLoss, to, 27)
                    }
                }
            }
        }
    }

    private func copy<T>(_ a: Shared<T>, _ from: Int, _ b: Shared<T>, _ to: Int, _ width: Int) {
        (b.values.baseAddress! + to * width).update(from: a.values.baseAddress! + from * width, count: width)
    }
    private func zero<T>(_ a: Shared<T>, _ row: Int, _ width: Int) {
        memset(a.values.baseAddress! + row * width, 0, width * MemoryLayout<T>.stride)
    }
    /// Moves a splat by an offset in its own axes.
    private func move(_ splats: Splats, _ i: Int, by local: SIMD3<Float>) {
        let r = splats[.rotation], q = simd_quatf(ix: r[4 * i + 1], iy: r[4 * i + 2], iz: r[4 * i + 3], r: r[4 * i]).normalized, moved = q.act(local)
        for k in 0..<3 { splats[.position][3 * i + k] += moved[k] }
    }
}
