import Foundation
import simd

/// Density control on the CPU, on the memory it shares with the GPU. The rules are those of InstantGS's
/// `densification_kernels.cu`; the order of the splats is kept, with the children in the place of their parent.
struct DensityControl {
    var recipe: Recipe
    var extent: Float
    /// Iteration of the last event that cleared all the moments.
    var momentsCleared = 0

    enum Origin: Sendable { case kept, copy, child(cell: SIMD3<Int32>, parts: SIMD3<Int32>), half(sign: Float) }
    struct Row: Sendable { var source: Int32; var origin: Origin }

    struct Outcome: Sendable { var before = 0, after = 0, clones = 0, children = 0, parents = 0, pruned = 0 }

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
            Self.changeOpacities(current) { min($0, 0.8) }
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
            Self.changeOpacities(current) { $0 * 0.9 }
            current.clearMoments(at: iteration)
            momentsCleared = iteration
        }
        if step.prunes {
            let least = Float(recipe.pruneMinimumOpacity), kept = current
            let rows: [Row] = collected(current.count) { range, rows in
                let opacities = kept[.opacity]
                for i in range where Self.sigmoid(opacities[i]) >= least { rows.append(Row(source: Int32(i), origin: .kept)) }
            }
            if rows.count < current.count {
                outcome.pruned += current.count - rows.count
                try gather(rows, from: current, to: other, keepsHistory: true, iteration: iteration, reorder: false)
                swap(&current, &other)
            }
        }
        outcome.after = current.count
        return (current, outcome)
    }

    private static func changeOpacities(_ splats: Splats, _ change: @Sendable (Float) -> Float) {
        parallel(splats.count) { range in
            let opacities = splats[.opacity]
            for i in range { opacities[i] = logit(change(sigmoid(opacities[i]))) }
        }
    }

    // MARK: Splits along a grid, where the photos have more detail than the splat

    private func structureRows(_ splats: Splats, iteration: Int, _ outcome: inout Outcome) -> [Row] {
        let count = splats.count, dense = 0.001 * extent, leastOpacity = Float(recipe.pruneMinimumOpacity)
        struct Fate { var clones = false, splits = false, prunes = false, safe = false }
        var fates: [Fate] = collected(count) { range, fates in for i in range {
            let s = splats.statistics.values[i], d = splats.details.values[i]
            let gradient = s.views > 0 ? s.gradient / Float(s.views) : 0, absolute = s.views > 0 ? s.absolute / Float(s.views) : 0
            let high = d.views > 0 ? Float(d.high) / Float(d.views) : 0, low = d.views > 0 ? Float(d.low) / Float(d.views) : 0
            let wantsDetail = high > 0.8 && gradient >= 1e-5
            let scales = splats[.scale], largest = exp(max(scales[3 * i], scales[3 * i + 1], scales[3 * i + 2])), counted = d.views > 0
            let clones = counted && largest <= dense && (wantsDetail || gradient >= 0.0002), splits = counted && largest > dense && (wantsDetail || absolute >= 0.0002)
            fates.append(Fate(clones: clones, splits: splits, prunes: low > 0.8 || s.seen & 1 == 0, safe: wantsDetail || clones || splits))
        } }
        // The splats whose loss is least curved in their opacity: Adam's second moment stands for the curvature.
        let budget = min(Int(Double(count) * recipe.prunedFraction), count - 1), beta = Float(recipe.beta2)
        let known = fates, cleared = momentsCleared
        let scores: [(Float, Int32)] = collected(count) { range, scores in for i in range where !known[i].prunes && !known[i].safe {
            let opacity = Self.sigmoid(splats[.opacity][i])
            let steps = max(iteration - max(Int(splats.momentStart[i]), cleared), 1)
            let moment = splats.second[Splats.Group.opacity.rawValue].values[i] / (1 - pow(beta, Float(steps)))
            if opacity >= leastOpacity && moment > 0 { scores.append((moment / max((1 - opacity) * (1 - opacity), 1e-6), Int32(i))) }
        } }
        var left = max(0, min(budget, scores.count - 1))
        if left > 0 {
            var values = scores.map(\.0)
            let limit = select(&values, rank: left - 1)
            // All those below the limit, then as many of those on it as there is still room for.
            for (score, i) in scores where score < limit { fates[Int(i)].prunes = true; left -= 1 }
            for (score, i) in scores where score == limit && left > 0 { fates[Int(i)].prunes = true; left -= 1 }
        }

        let decided = fates
        let results: [(rows: [Row], outcome: Outcome)] = collected(count, grain: 65536) { range, results in
          var rows: [Row] = [], outcome = Outcome()
          rows.reserveCapacity(range.count * 2)
          for i in range {
            let fate = decided[i]
            let opaque = Self.sigmoid(splats[.opacity][i]) >= leastOpacity
            var hasChildren = false
            if fate.splits {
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
            if opaque && !fate.prunes && !hasChildren { rows.append(Row(source: Int32(i), origin: .kept)) } else if !hasChildren { outcome.pruned += 1 }
            if fate.clones {
                outcome.clones += 1
                if opaque { rows.append(Row(source: Int32(i), origin: .copy)) }
            }
          }
          results.append((rows, outcome))
        }
        return Self.joined(results, &outcome)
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
        let least = Float(recipe.splitMinimumOpacity), fade = Float(recipe.splitOpacity), leastSplit = gated ? Float(recipe.pruneMinimumOpacity) : 0
        @Sendable func score(_ i: Int) -> Float {
            let s = splats.statistics.values[i]
            let gradient = s.views > 0 ? s.gradient / Float(s.views) : 0, absolute = s.views > 0 ? s.absolute / Float(s.views) : 0
            let agreement = min(1, max(0, (gradient + 1e-8) / (absolute + 1e-8)))
            return absolute * (0.8 + 25 * pow(1 - agreement, 15))
        }
        var threshold = Float(recipe.splitThreshold)
        let room = max(0, recipe.maximumSplats - splats.count), first = threshold
        var wanted: [Float] = collected(splats.count) { range, scores in for i in range { let s = score(i); if s >= first { scores.append(s) } } }
        if wanted.count > room { threshold = room == 0 ? .infinity : select(&wanted, rank: wanted.count - room) }
        let last = threshold
        let results: [(rows: [Row], outcome: Outcome)] = collected(splats.count, grain: 65536) { range, results in
            var rows: [Row] = [], part = Outcome()
            rows.reserveCapacity(range.count * 2)
            for i in range {
                let opacity = Self.sigmoid(splats[.opacity][i])
                if score(i) >= last && (!gated || opacity * fade >= leastSplit) {
                    part.parents += 1
                    part.children += 2
                    if opacity * fade >= least { for sign in [Float(1), -1] { rows.append(Row(source: Int32(i), origin: .half(sign: sign))) } }
                } else if opacity >= least {
                    rows.append(Row(source: Int32(i), origin: .kept))
                } else { part.pruned += 1 }
            }
            results.append((rows, part))
        }
        return Self.joined(results, &outcome)
    }

    private static func joined(_ results: [(rows: [Row], outcome: Outcome)], _ outcome: inout Outcome) -> [Row] {
        for part in results.map(\.outcome) {
            outcome.clones += part.clones; outcome.children += part.children; outcome.parents += part.parents; outcome.pruned += part.pruned
        }
        return collected(results.count, grain: 1) { range, rows in for i in range { rows = results[i].rows } }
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
