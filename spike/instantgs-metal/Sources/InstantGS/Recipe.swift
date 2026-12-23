import Foundation

/// The settings of a training: InstantGS's defaults (`arguments/__init__.py`), changed by its Quality preset (`full_eval.py`).
public struct Recipe: Sendable {
    public var iterations = 1000
    /// Views in a step, up to the iteration where the next size starts.
    public var batches: [(size: Int, until: Int)] = [(4, 800), (2, .max)]
    /// How many times smaller the photos are, up to the iteration where the next size starts; then full size.
    public var reductions: [(factor: Double, until: Int)] = [(4, 400), (2, 600)]
    public var degreeSteps = [150, 350, 550]

    public var meanRate = (first: 0.00016, last: 5e-6)  // times the extent of the scene
    public var baseRate = 0.0025, restRate = 0.00065, opacityRate = 0.05
    public var scaleRate = (first: 0.04, last: 0.01), rotationRate = (first: 0.004, last: 0.002)
    public var beta1 = 0.6, beta2 = 0.9985, epsilon = 1e-8
    /// How much of the running average of opacities and scales each of the last steps keeps.
    public var averageKeep = 0.98

    /// Weight of 1 - SSIM; L1 takes the rest.
    public var dssim = 0.65, l2 = 6.0
    public var entropy = 0.03, scalePenalty = 1e-7
    public var boxScale = 0.25
    /// Train for the filter of the original 3DGS instead of InstantGS's own.
    public var standardFilter = false

    public var densifyFrom = 60, densifyUntil = 700
    public var splitInterval = 40, splitThreshold = 0.0005 * 1.5
    public var splitShrink = 0.45, splitOffset = 1.0, splitOpacity = 0.8, splitMinimumOpacity = 0.005
    public var structureInterval = 200, structureOpacity = 1.0, structureScalePower = 1.0
    /// The share of the points on each side that the first box of splats leaves out. InstantGS: 0.
    public var boxOutside = 0.0
    /// Splits stop here; not in InstantGS, which has no limit and passes 4 million on a long video.
    public var maximumSplats = Int.max
    public var pruneSteps: Set<Int> = [500, 750]
    public var pruneMinimumOpacity = 0.05, prunedFraction = 0.25

    /// Steps from a structure event to the next fade of the opacities, steps with the entropy term after it, and steps from one count of the detail to the next.
    var fadeDelay = 50, entropySpan = 100, detailInterval = 20

    public init() {}

    /// The same events with `factor` times the steps between them, for more views of each photo; not in InstantGS.
    public func stretched(by factor: Int) -> Recipe {
        var r = self
        r.iterations *= factor
        r.batches = batches.map { ($0.size, $0.until == .max ? .max : $0.until * factor) }
        r.reductions = reductions.map { ($0.factor, $0.until * factor) }
        r.degreeSteps = degreeSteps.map { $0 * factor }
        r.pruneSteps = Set(pruneSteps.map { $0 * factor })
        for path in [\Recipe.densifyFrom, \.densifyUntil, \.splitInterval, \.structureInterval, \.fadeDelay, \.entropySpan, \.detailInterval] { r[keyPath: path] *= factor }
        return r
    }

    /// The preset that InstantGS calls Quality.
    public static var quality: Recipe {
        var r = Recipe()
        r.iterations = 1600
        r.batches = [(8, 900), (2, .max)]
        r.reductions = [(8, 400), (4, 500), (2, 750)]
        r.degreeSteps = [50, 150, 300]
        r.meanRate.last = 1e-6
        r.scaleRate = (0.02, 0.005)
        r.entropy = 0.001
        r.l2 = 50
        r.densifyUntil = 900
        r.splitThreshold = 0.0005 * 1.15
        r.splitShrink = 0.2
        r.splitOpacity = 0.5
        r.structureInterval = 100
        r.structureScalePower = 0.5
        r.pruneSteps = Set(stride(from: 400, through: 1000, by: 50))
        r.pruneMinimumOpacity = 0.01
        r.prunedFraction = 0.1
        return r
    }

    /// The Quality preset with the weights InstantGS uses on Tanks and Temples.
    public static var qualityTanksAndTemples: Recipe {
        var r = quality
        r.dssim = 1
        r.l2 = 15
        r.boxScale = 0.7
        return r
    }

    /// Ours, for Brush, SuperSplat and other viewers, chosen on two phone videos and truck (see `DECISIONS.md`).
    public static var viewers: Recipe {
        var r = qualityTanksAndTemples
        r.standardFilter = true
        r.boxScale = 1
        r.boxOutside = 0.005
        r.maximumSplats = 3_000_000
        return r
    }

    public struct Step: Sendable {
        public enum Density: Sendable { case none, structure, split }
        public var views = 1
        /// Index in `reductions` plus one, or zero at full size.
        public var reduction = 0
        public var degree = 0
        public var collectsGradients = false, collectsDetail = false
        public var entropy = 0.0, scalePenalty = 0.0
        public var density = Density.none
        public var fadesOpacity = false, prunes = false, startsAverage = false
        public var changesModel: Bool { density != .none || fadesOpacity || prunes }
    }

    /// What each iteration does, from 1 to `iterations - 1`; the first element is not used.
    public var plan: [Step] {
        func every(_ interval: Int) -> [Int] {
            Array(stride(from: max(1, densifyFrom / interval + 1) * interval, to: min(densifyUntil, iterations), by: interval))
        }
        let structure = Set(every(structureInterval)), split = Set(every(splitInterval)).subtracting(structure)
        // As Python's range: its end is the limit of the densification.
        let fades = Set(structure.map { $0 + fadeDelay }.filter { $0 < min(densifyUntil, iterations) })
        let lastStructure = structure.max() ?? -1, lastDensity = structure.union(split).max() ?? -1
        let averageFrom = max(1, densifyUntil, pruneSteps.max() ?? -1)
        return (0...iterations).map { i in
            var step = Step()
            step.views = batches.first { i < $0.until }!.size
            step.reduction = i > 0 && i < iterations ? (reductions.firstIndex { i < $0.until }.map { $0 + 1 } ?? 0) : 0
            step.degree = degreeSteps.filter { $0 <= i }.count
            step.collectsGradients = i <= lastDensity
            step.collectsDetail = i <= lastStructure && i % detailInterval == 0
            step.scalePenalty = i <= densifyUntil ? scalePenalty : 0
            step.density = structure.contains(i) ? .structure : split.contains(i) ? .split : .none
            step.fadesOpacity = fades.contains(i)
            step.prunes = pruneSteps.contains(i)
            step.startsAverage = i == averageFrom && averageKeep > 0 && averageFrom < iterations
            // Every other step of those that follow each structure event.
            if let event = structure.filter({ $0 < i && i <= $0 + entropySpan }).max(), (i - event) % 2 == 1, i < iterations { step.entropy = entropy }
            return step
        }
    }

    static func decayed(_ rate: (first: Double, last: Double), _ progress: Double) -> Double {
        exp(log(rate.first) * (1 - progress) + log(rate.last) * progress)
    }
}
