import Foundation
import Metal
import simd

struct ViewData {
    var row0, row1, row2, centre: SIMD4<Float>
    var fx, fy, cx, cy, limitX, limitY: Float
    var padding = SIMD2<Float>()

    init(_ camera: Camera, width: Int, height: Int) {
        let r = camera.rotation, t = camera.translation
        row0 = SIMD4(r[0].x, r[1].x, r[2].x, t.x)
        row1 = SIMD4(r[0].y, r[1].y, r[2].y, t.y)
        row2 = SIMD4(r[0].z, r[1].z, r[2].z, t.z)
        centre = SIMD4(camera.centre, 1)
        let sx = Float(width) / Float(camera.width), sy = Float(height) / Float(camera.height)
        (fx, fy, cx, cy) = (camera.fx * sx, camera.fy * sy, camera.cx * sx - 0.5, camera.cy * sy - 0.5)
        limitX = 1.3 * Float(width) / (2 * fx)
        limitY = 1.3 * Float(height) / (2 * fy)
    }
}

struct Uniforms {
    var count: UInt32 = 0, views: UInt32 = 1, width: UInt32 = 0, height: UInt32 = 0
    var tilesWide: UInt32 = 0, tilesHigh: UInt32 = 0, degree: UInt32 = 0, step: UInt32 = 0
    var boxScale: Float = 1, dssim: Float = 0, l2: Float = 0, entropy: Float = 0
    var scalePenalty: Float = 0, scaleRate: Float = 0, opacityRate: Float = 0, extra: Float = 0
    var beta1: Float = 0, beta2: Float = 0, epsilon: Float = 1e-8, inverseRoot2: Float = 1
    var rateMean: Float = 0, rateScale: Float = 0, rateRotation: Float = 0, rateOpacity: Float = 0
    var rateBase: Float = 0, rateRest: Float = 0, room: UInt32 = 0, padding: Float = 0
    var background = SIMD4<Float>()
}

public enum TrainingError: Error { case gpu(String), overflow(String) }

/// The device, the kernels, and the buffers of one step.
final class Pipeline {
    static let framesInFlight = 3, counterWords = 32
    let device: any MTLDevice, queue: any MTLCommandQueue
    private let library: any MTLLibrary
    private var states: [String: any MTLComputePipelineState] = [:]
    private let minimumAlpha: Float, standard: Bool

    init(minimumAlpha: Float = 1.0 / 256, standard: Bool = false) throws {
        (self.minimumAlpha, self.standard) = (minimumAlpha, standard)
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw TrainingError.gpu("no Metal device") }
        (self.device, self.queue) = (device, queue)
        let options = MTLCompileOptions()
        options.mathMode = .fast
        options.languageVersion = .version3_2
        library = try device.makeLibrary(source: String(contentsOf: Bundle.module.url(forResource: "Kernels", withExtension: "metal")!, encoding: .utf8), options: options)
    }

    func state(_ name: String, tile: Int, statistics: Bool) throws -> any MTLComputePipelineState {
        let key = "\(name) \(tile) \(statistics)"
        if let state = states[key] { return state }
        let constants = MTLFunctionConstantValues()
        var side = UInt32(tile), flag = statistics, alpha = minimumAlpha, standard = standard
        constants.setConstantValue(&side, type: .uint, index: 0)
        constants.setConstantValue(&flag, type: .bool, index: 1)
        constants.setConstantValue(&alpha, type: .float, index: 2)
        constants.setConstantValue(&standard, type: .bool, index: 3)
        let state = try device.makeComputePipelineState(function: library.makeFunction(name: name, constantValues: constants))
        states[key] = state
        return state
    }

    func buffer(_ bytes: Int) throws -> any MTLBuffer {
        guard let buffer = device.makeBuffer(length: max(bytes, 16), options: .storageModeShared) else { throw TrainingError.gpu("no memory for \(bytes) bytes") }
        return buffer
    }
}

/// Buffers for the splats in view and the images of a step.
final class Workspace {
    var projected, depths, slots, covariances, gradients, pairs, sorted, tileCounts, tileStarts, cursors, useful, image, derivatives, loss: any MTLBuffer
    /// How many splats can be in view, summed over the views of a step, and on how many tiles.
    let room, pairCapacity: Int

    /// `slots`: splats times views, whether in view or not.
    init(_ pipeline: Pipeline, splats: Int, slots slotCount: Int? = nil, pairs capacity: Int, pixels: Int, tiles: Int) throws {
        (room, pairCapacity) = (splats, capacity)
        projected = try pipeline.buffer(36 * splats)
        depths = try pipeline.buffer(8 * splats)
        slots = try pipeline.buffer(4 * (slotCount ?? splats))
        covariances = try pipeline.buffer(12 * splats)
        gradients = try pipeline.buffer(48 * splats)
        pairs = try pipeline.buffer(8 * capacity)
        sorted = try pipeline.buffer(4 * capacity)
        tileCounts = try pipeline.buffer(4 * tiles)
        tileStarts = try pipeline.buffer(4 * tiles)
        cursors = try pipeline.buffer(4 * tiles)
        useful = try pipeline.buffer(4 * tiles)
        image = try pipeline.buffer(16 * pixels)
        derivatives = try pipeline.buffer(36 * pixels)
        loss = try pipeline.buffer(12 * pixels)
    }
}

/// What a step needs to know about the photos of its views: targets for the loss, and maps of the detail for density control.
struct Targets {
    var photos: any MTLBuffer
    var starts: [UInt32]
    var detail: (any MTLBuffer)?
    var detailStarts: [UInt32] = []
}

final class Renderer {
    let pipeline: Pipeline, workspace: Workspace
    init(_ pipeline: Pipeline, _ workspace: Workspace) { (self.pipeline, self.workspace) = (pipeline, workspace) }

    static func tile(width: Int) -> Int { width <= 400 ? 8 : 16 }

    /// Encodes one step: the forward pass and, with targets, the gradients and the update.
    func encode(_ commands: any MTLCommandBuffer, _ splats: Splats, _ views: [ViewData], _ uniforms: Uniforms, counters: any MTLBuffer,
                targets: Targets? = nil, averages: (any MTLBuffer)? = nil, keep: Float = 0, statistics: Bool = false) throws {
        var u = uniforms
        let tile = Self.tile(width: Int(u.width)), w = workspace
        (u.count, u.views, u.room) = (UInt32(splats.count), UInt32(views.count), UInt32(w.room))
        (u.tilesWide, u.tilesHigh) = ((u.width + UInt32(tile) - 1) / UInt32(tile), (u.height + UInt32(tile) - 1) / UInt32(tile))
        let tiles = Int(u.tilesWide * u.tilesHigh) * views.count, grid = MTLSize(width: Int(u.tilesWide), height: Int(u.tilesHigh), depth: views.count)
        let quads = MTLSize(width: tile * tile / 4, height: 1, depth: 1), pixels = MTLSize(width: Int(u.width), height: Int(u.height), depth: views.count)
        let parameters = splats.parameters.map(\.buffer)

        guard let blit = commands.makeBlitCommandEncoder() else { throw TrainingError.gpu("no encoder") }
        blit.fill(buffer: counters, range: 0..<4 * Pipeline.counterWords, value: 0)
        for buffer in [w.tileCounts, w.cursors, w.useful] { blit.fill(buffer: buffer, range: 0..<4 * tiles, value: 0) }
        blit.endEncoding()
        guard let encoder = commands.makeComputeCommandEncoder() else { throw TrainingError.gpu("no encoder") }
        func use(_ name: String, _ buffers: [any MTLBuffer]) throws -> any MTLComputePipelineState {
            let state = try pipeline.state(name, tile: tile, statistics: statistics)
            encoder.setComputePipelineState(state)
            for (index, buffer) in buffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index) }
            return state
        }
        func set(_ index: Int) { encoder.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: index) }
        func setViews(_ index: Int) { views.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: index) } }
        let group = MTLSize(width: 256, height: 1, depth: 1)

        _ = try use("project", parameters)
        setViews(6); set(7)
        for (k, buffer) in [w.projected, w.depths, w.slots, counters, w.tileCounts, w.covariances].enumerated() { encoder.setBuffer(buffer, offset: 0, index: 8 + k) }
        encoder.dispatchThreads(MTLSize(width: splats.count, height: views.count, depth: 1), threadsPerThreadgroup: group)

        let offsets = try use("offsets", [w.tileCounts, w.tileStarts, counters])
        var tileCount = UInt32(tiles), capacity = UInt32(w.pairCapacity)
        encoder.setBytes(&tileCount, length: 4, index: 3)
        encoder.setBytes(&capacity, length: 4, index: 4)
        encoder.setBytes(&u.room, length: 4, index: 5)
        let workers = min(1024, offsets.maxTotalThreadsPerThreadgroup)
        encoder.setThreadgroupMemoryLength(12 * workers, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: workers, height: 1, depth: 1))

        _ = try use("scatter", [w.projected, w.depths, w.tileStarts, w.cursors, w.pairs, counters])
        set(6)
        encoder.dispatchThreadgroups(indirectBuffer: counters, indirectBufferOffset: 16, threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))

        _ = try use("sortTile", [w.tileCounts, w.tileStarts, w.pairs, w.sorted])
        encoder.setThreadgroupMemoryLength(32768, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: tiles, height: 1, depth: 1), threadsPerThreadgroup: group)

        _ = try use("rasterize", [w.sorted, w.tileCounts, w.tileStarts, w.projected, w.image, w.useful])
        set(6)
        encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: quads)

        if let targets {
            var starts = targets.starts
            _ = try use("windowDerivatives", [w.image, targets.photos])
            encoder.setBytes(&starts, length: 4 * starts.count, index: 2)
            set(3)
            encoder.setBuffer(w.derivatives, offset: 0, index: 4)
            encoder.dispatchThreads(pixels, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            _ = try use("lossGradient", [w.image, targets.photos])
            encoder.setBytes(&starts, length: 4 * starts.count, index: 2)
            set(3)
            encoder.setBuffer(w.derivatives, offset: 0, index: 4)
            encoder.setBuffer(w.loss, offset: 0, index: 5)
            encoder.dispatchThreads(pixels, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))

            _ = try use("clearGradients", [w.gradients, counters])
            encoder.dispatchThreadgroups(indirectBuffer: counters, indirectBufferOffset: 16, threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            _ = try use("rasterizeBackward", [w.sorted, w.useful, w.tileStarts, w.projected, w.image, w.loss])
            set(6)
            encoder.setBuffer(w.gradients, offset: 0, index: 7)
            encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: quads)

            if let detail = targets.detail {
                var starts = targets.detailStarts
                _ = try use("detail", Array(parameters[0..<4]) + [w.slots, w.gradients, w.projected, w.covariances, detail])
                encoder.setBytes(&starts, length: 4 * starts.count, index: 9)
                encoder.setBuffer(w.loss, offset: 0, index: 10)
                setViews(11); set(12)
                for (k, buffer) in [counters, splats.details.buffer, splats.probes.buffer, splats.probeLoss.buffer].enumerated() { encoder.setBuffer(buffer, offset: 0, index: 13 + k) }
                encoder.dispatchThreads(MTLSize(width: splats.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            }

            let moments = zip(splats.first, splats.second).flatMap { [$0.buffer, $1.buffer] }
            _ = try use("step", parameters + moments + [w.slots, w.gradients])
            setViews(20); set(21)
            for (k, buffer) in [counters, splats.statistics.buffer, w.projected].enumerated() { encoder.setBuffer(buffer, offset: 0, index: 22 + k) }
            encoder.dispatchThreads(MTLSize(width: splats.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            if let averages {
                var keep = keep
                _ = try use("average", [splats[buffer: .opacity], splats[buffer: .scale], averages])
                encoder.setBytes(&keep, length: 4, index: 3)
                encoder.dispatchThreads(MTLSize(width: splats.count, height: 1, depth: 1), threadsPerThreadgroup: group)
            }
        }
        encoder.endEncoding()
    }
}

extension Splats {
    subscript(buffer group: Group) -> any MTLBuffer { parameters[group.rawValue].buffer }
}

public final class Trainer {
    public struct Report: Codable {
        public var seconds = 0.0, loading = 0.0, density = 0.0, waiting = 0.0, gpu = 0.0
        public var splats = 0, views = 0, droppedPairs = 0, skippedSteps = 0, longestTile = 0, mostPairs = 0
    }
    public private(set) var report = Report()
    public var log: (String) -> Void = { print($0) }

    let dataset: Dataset, recipe: Recipe, pipeline: Pipeline
    private(set) var splats: Splats
    private var renderer: Renderer
    private var spare: Splats
    private let plan: [Recipe.Step]
    private var batches: [[Int]] = []
    /// The photos at full size and at each reduction. Those at full size stay on disk, and `stream` reads them.
    private var levels: [(photos: (any MTLBuffer)?, width: [Int], height: [Int], starts: [UInt32])] = []
    private var stream: PhotoStream?
    private let buffers: (slots: Int, pixels: Int, tiles: Int)
    /// The most splats that a view of the last steps had, and the most pairs of a step.
    private var inView = 0, pairs = 0
    private var detail: [Int: (buffer: any MTLBuffer, starts: [UInt32])] = [:]

    /// Reads the photos and prepares the first splats.
    public init(dataset: Dataset, recipe: Recipe, seed: UInt64 = 42) throws {
        // The splits on a grid may go a little over the limit of the recipe.
        let capacity = max(dataset.points.count + 1536, recipe.maximumSplats < 4_000_000 ? recipe.maximumSplats * 11 / 10 : 4_000_000)
        let start = ContinuousClock.now
        (self.dataset, self.recipe) = (dataset, recipe)
        pipeline = try Pipeline(standard: recipe.standardFilter)
        plan = recipe.plan
        splats = Splats(pipeline.device, capacity: capacity)
        spare = Splats(pipeline.device, capacity: capacity)
        let cameras = dataset.training, mostViews = plan[1..<recipe.iterations].map(\.views).max()!
        var pixels = 0, tiles = 0
        for reduction in 0...recipe.reductions.count {
            let views = plan[1..<recipe.iterations].filter { $0.reduction == reduction }.map(\.views).max() ?? 1
            let factor = reduction == 0 ? 1 : recipe.reductions[reduction - 1].factor
            let w = Int((Double(cameras.map(\.width).max()!) / factor).rounded(.up)), h = Int((Double(cameras.map(\.height).max()!) / factor).rounded(.up))
            let tile = Renderer.tile(width: w)
            pixels = max(pixels, w * h * views)
            tiles = max(tiles, (w / tile + 2) * (h / tile + 2) * views)
        }
        buffers = (capacity * mostViews, pixels, tiles)
        renderer = Renderer(pipeline, try Workspace(pipeline, splats: capacity, slots: buffers.slots, pairs: 32 << 20, pixels: pixels, tiles: tiles))
        drawBatches(seed: seed)
        try loadPhotos()
        let order = Splats.mortonOrder({ dataset.points[$0] }, count: dataset.points.count)
        splats.start(points: order.map { dataset.points[Int($0)] }, colors: order.map { dataset.colors[Int($0)] }, outside: recipe.boxOutside)
        report.loading = seconds(since: start)
    }

    private func seconds(since start: ContinuousClock.Instant) -> Double {
        let d = (ContinuousClock.now - start).components
        return Double(d.seconds) + Double(d.attoseconds) * 1e-18
    }

    private struct Random: RandomNumberGenerator {  // SplitMix64
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9; z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
    }

    /// Every photo comes up once before any comes up again. The photos of a step have the same size and are all different.
    private func drawBatches(seed: UInt64) {
        var random = Random(state: seed), deck: [Int] = []
        let cameras = dataset.training
        func size(_ i: Int) -> [Int] { [cameras[i].width, cameras[i].height] }
        batches = plan.indices.map { iteration in
            guard iteration > 0 && iteration < recipe.iterations else { return [] }
            var batch: [Int] = []
            if deck.isEmpty { deck = Array(cameras.indices).shuffled(using: &random) }
            batch.append(deck.removeLast())
            let alike = cameras.indices.filter { size($0) == size(batch[0]) }.count
            while batch.count < min(plan[iteration].views, alike) {
                if let at = deck.lastIndex(where: { size($0) == size(batch[0]) && !batch.contains($0) }) {
                    batch.append(deck.remove(at: at))
                } else { deck = Array(cameras.indices).shuffled(using: &random) + deck }
            }
            return batch
        }
    }

    private func loadPhotos() throws {
        let cameras = dataset.training, factors = [1] + recipe.reductions.map(\.factor)
        // The maps of detail that density control will ask for: photo and reduction.
        var wanted = Set<SIMD2<Int>>()
        for (iteration, step) in plan.enumerated() where step.collectsDetail && iteration > 0 { for view in batches[iteration] { wanted.insert(SIMD2(view, step.reduction)) } }
        // Each photo goes straight to its place in the memory of the GPU: a second copy of a long video would be gigabytes.
        for factor in factors {
            let sizes = cameras.map { Photo.size($0.width, $0.height, reducedBy: factor) }
            var starts: [UInt32] = [], total = 0
            for size in sizes { starts.append(UInt32(total)); total += size.width * size.height }
            levels.append((factor == 1 ? nil : try pipeline.buffer(4 * total), sizes.map(\.width), sizes.map(\.height), starts))
        }
        nonisolated(unsafe) var maps: [SIMD2<Int>: [Float]] = [:], failure: (any Error)?
        nonisolated(unsafe) let places = levels.map { (memory: $0.photos?.contents(), starts: $0.starts) }
        let lock = NSLock(), dataset = dataset, needed = wanted
        DispatchQueue.concurrentPerform(iterations: cameras.count) { i in
            do {
                let full = try dataset.photo(cameras[i])
                for (level, factor) in factors.enumerated() {
                    let photo = level == 0 ? full : full.reduced(by: factor)
                    if let memory = places[level].memory {
                        photo.pixels.withUnsafeBytes { (memory + 4 * Int(places[level].starts[i])).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                    }
                    if needed.contains(SIMD2(i, level)) {
                        let map = StructureTensor.detail(of: photo)
                        lock.withLock { maps[SIMD2(i, level)] = map }
                    }
                }
            } catch { lock.withLock { failure = error } }
        }
        if let failure { throw failure }
        let full = plan.indices.filter { !batches[$0].isEmpty && plan[$0].reduction == 0 }.map { batches[$0] }
        stream = try PhotoStream(pipeline, steps: full, sizes: cameras.map { $0.width * $0.height }) { try dataset.photo(cameras[$0]) }
        for (iteration, step) in plan.enumerated() where step.collectsDetail && iteration > 0 {
            let parts = batches[iteration].map { maps[SIMD2($0, step.reduction)]! }, buffer = try pipeline.buffer(4 * parts.reduce(0) { $0 + $1.count })
            var starts: [UInt32] = [], total = 0
            for part in parts {
                part.withUnsafeBytes { (buffer.contents() + 4 * total).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                starts.append(UInt32(total))
                total += part.count
            }
            detail[iteration] = (buffer, starts)
        }
    }

    private func uniforms(_ iteration: Int, _ step: Recipe.Step, width: Int, height: Int) -> Uniforms {
        let progress = Double(iteration) / Double(recipe.iterations), correction = 1 - pow(recipe.beta1, Double(iteration))
        var u = Uniforms()
        (u.width, u.height, u.degree, u.step) = (UInt32(width), UInt32(height), UInt32(step.degree), UInt32(iteration))
        (u.boxScale, u.dssim, u.l2) = (Float(recipe.boxScale), Float(recipe.dssim), Float(recipe.l2))
        (u.entropy, u.scalePenalty) = (Float(step.entropy), Float(step.scalePenalty))
        let scaleRate = Recipe.decayed(recipe.scaleRate, progress)
        (u.scaleRate, u.opacityRate) = (Float(scaleRate), Float(recipe.opacityRate))
        (u.beta1, u.beta2, u.epsilon) = (Float(recipe.beta1), Float(recipe.beta2), Float(recipe.epsilon))
        u.inverseRoot2 = Float(1 / (1 - pow(recipe.beta2, Double(iteration))).squareRoot())
        u.rateMean = Float(Recipe.decayed(recipe.meanRate, progress) * Double(dataset.extent) / correction)
        u.rateScale = Float(scaleRate / correction)
        u.rateRotation = Float(Recipe.decayed(recipe.rotationRate, progress) / correction)
        u.rateOpacity = Float(recipe.opacityRate / correction)
        u.rateBase = Float(recipe.baseRate / correction)
        u.rateRest = Float(recipe.restRate / correction)
        return u
    }

    /// Larger buffers, for steps of `views`. Only while the GPU has nothing to do.
    private func makeRoom(views: Int) throws {
        let now = renderer.workspace
        renderer = Renderer(pipeline, try Workspace(
            pipeline, splats: max(now.room, inView * views * 5 / 4), slots: buffers.slots, pairs: max(now.pairCapacity, pairs * 5 / 4), pixels: buffers.pixels, tiles: buffers.tiles))
    }

    /// The number of the last step.
    public var lastStep: Int { recipe.iterations - 1 }

    /// Runs all the steps. `progress` hears of each one that is done; `snapshot` runs every `snapshotEvery` steps, when it may export the splats.
    public func train(snapshotEvery: Int? = nil, snapshot: (Int) throws -> Void = { _ in }, progress: (Int) -> Void = { _ in }) throws {
        let start = ContinuousClock.now, last = lastStep
        var control = DensityControl(recipe: recipe, extent: dataset.extent), averages: (any MTLBuffer)?
        let counters = try (0..<Pipeline.framesInFlight).map { _ in try pipeline.buffer(4 * Pipeline.counterWords) }
        typealias Sent = (commands: any MTLCommandBuffer, counters: any MTLBuffer, step: Int, views: Int, full: Int?)
        var pending: [Sent] = [], fullSteps = 0
        func finish(_ item: Sent) throws {
            let wait = ContinuousClock.now
            item.commands.waitUntilCompleted()
            report.waiting += seconds(since: wait)
            if let error = item.commands.error { throw TrainingError.gpu("\(error)") }
            report.gpu += item.commands.gpuEndTime - item.commands.gpuStartTime
            let words = item.counters.contents().bindMemory(to: UInt32.self, capacity: Pipeline.counterWords)
            report.mostPairs = max(report.mostPairs, Int(words[1]))
            report.longestTile = max(report.longestTile, Int(words[2]))
            report.droppedPairs += Int(words[3])
            if words[7] != 0 { report.skippedSteps += 1 }
            // A tenth more than the fullest view: the next one may be fuller.
            inView = max(inView, Int(words[0]) * 11 / 10 / item.views)
            pairs = max(pairs, Int(words[1]) * 11 / 10)
            if let full = item.full { stream?.finished(full) }
            progress(item.step)
        }
        for iteration in 1...last {
            let step = plan[iteration], batch = batches[iteration], level = levels[step.reduction]
            if pending.count == Pipeline.framesInFlight { try finish(pending.removeFirst()) }
            if inView * batch.count > renderer.workspace.room || pairs > renderer.workspace.pairCapacity {
                while !pending.isEmpty { try finish(pending.removeFirst()) }
                try makeRoom(views: batch.count)
            }
            let width = level.width[batch[0]], height = level.height[batch[0]]
            let views = batch.map { ViewData(dataset.training[$0], width: width, height: height) }
            var targets: Targets, full: Int?
            if let photos = level.photos {
                targets = Targets(photos: photos, starts: batch.map { level.starts[$0] })
            } else {
                full = fullSteps
                fullSteps += 1
                let (photos, starts) = try stream!.take(full!)
                targets = Targets(photos: photos, starts: starts)
            }
            if let map = detail.removeValue(forKey: iteration) { (targets.detail, targets.detailStarts) = (map.buffer, map.starts) }
            guard let commands = pipeline.queue.makeCommandBuffer() else { throw TrainingError.gpu("no command buffer") }
            let used = counters[iteration % Pipeline.framesInFlight]
            try renderer.encode(
                commands, splats, views, uniforms(iteration, step, width: width, height: height), counters: used, targets: targets,
                averages: averages, keep: Float(recipe.averageKeep), statistics: step.collectsGradients)
            commands.commit()
            pending.append((commands, used, iteration, batch.count, full))
            report.views += batch.count
            let exports = iteration < last && snapshotEvery.map { iteration % $0 == 0 } ?? false
            if step.changesModel || step.startsAverage || exports || iteration % 200 == 0 {
                while !pending.isEmpty { try finish(pending.removeFirst()) }
                let clock = ContinuousClock.now
                if step.changesModel {
                    let result = try control.run(step, iteration: iteration, splats, spare: spare)
                    if result.splats !== splats { spare = splats; splats = result.splats }
                    let o = result.outcome, growth = Double(o.after) / Double(o.before)
                    if step.density != .none { (inView, pairs) = (Int(Double(inView) * growth), Int(Double(pairs) * growth)) }
                    log(String(format: "%5d  %6.1f s  %9d splats  %@ +%d clones, %d parents -> %d children, -%d", iteration, seconds(since: start), o.after,
                               "\(step.density)\(step.fadesOpacity ? " fade" : "")\(step.prunes ? " prune" : ""):", o.clones, o.parents, o.children, o.pruned))
                } else { log(String(format: "%5d  %6.1f s  %9d splats", iteration, seconds(since: start), splats.count)) }
                if step.startsAverage {
                    let buffer = try pipeline.buffer(16 * splats.count), values = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: splats.count)
                    for i in 0..<splats.count { values[i] = SIMD4(splats[.scale][3 * i], splats[.scale][3 * i + 1], splats[.scale][3 * i + 2], splats[.opacity][i]) }
                    averages = buffer
                }
                report.density += seconds(since: clock)
                if exports { try snapshot(iteration) }
            }
        }
        while !pending.isEmpty { try finish(pending.removeFirst()) }
        if let averages {
            let values = averages.contents().bindMemory(to: SIMD4<Float>.self, capacity: splats.count)
            for i in 0..<splats.count {
                for k in 0..<3 { splats[.scale][3 * i + k] = values[i][k] }
                splats[.opacity][i] = values[i].w
            }
        }
        report.seconds = seconds(since: start)
        report.splats = splats.count
    }

    /// A photo from a camera, with the rasterizer of the training.
    public func render(_ camera: Camera) throws -> Photo {
        guard let commands = pipeline.queue.makeCommandBuffer() else { throw TrainingError.gpu("no command buffer") }
        var u = Uniforms()
        (u.width, u.height, u.degree, u.boxScale) = (UInt32(camera.width), UInt32(camera.height), UInt32(plan[recipe.iterations - 1].degree), Float(recipe.boxScale))
        let counters = try pipeline.buffer(4 * Pipeline.counterWords)
        try renderer.encode(commands, splats, [ViewData(camera, width: camera.width, height: camera.height)], u, counters: counters)
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw TrainingError.gpu("\(error)") }
        guard counters.contents().bindMemory(to: UInt32.self, capacity: 8)[7] == 0 else { throw TrainingError.overflow("the view does not fit the buffers") }
        let count = camera.width * camera.height, values = renderer.workspace.image.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        return Photo(width: camera.width, height: camera.height, pixels: (0..<count).map {
            var v = values[$0].clamped(lowerBound: .zero, upperBound: .one) * 255
            v.w = 255
            return SIMD4<UInt8>(v, rounding: .toNearestOrAwayFromZero)
        })
    }

    public func export(_ url: URL) throws { try splats.writePLY(url) }
}
