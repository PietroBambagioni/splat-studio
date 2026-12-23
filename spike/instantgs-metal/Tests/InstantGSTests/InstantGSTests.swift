import Foundation
import Metal
import Testing
import simd
@testable import InstantGS

struct SmallRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 31) }
}

@Suite struct RecipeTests {
    struct Golden: Decodable { var events: [String: [JSONNumber]]; var plan: [[Int]]; var settings: [[JSONNumber]] }
    enum JSONNumber: Decodable {
        case value(Double)
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .value(b ? 1 : 0) } else { self = .value(try c.decode(Double.self)) }
        }
        var double: Double { if case .value(let v) = self { v } else { 0 } }
    }

    /// The plan that InstantGS's own code compiles for the Quality preset on truck.
    @Test func planIsInstantGSs() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: #require(Bundle.module.url(forResource: "quality_truck", withExtension: "json"))))
        let plan = Recipe.qualityTanksAndTemples.plan
        #expect(plan.count == golden.plan.count)
        for i in 1..<plan.count - 1 {
            let step = plan[i], settings = golden.settings[i].map(\.double), event = golden.events[String(i)]?.map(\.double)
            #expect([step.views, step.reduction] == golden.plan[i], "step \(i)")
            #expect(step.collectsDetail == (settings[1] == 1) && step.collectsGradients == (settings[2] == 1), "step \(i)")
            #expect(step.entropy == settings[3] && Double(step.degree) == settings[5], "step \(i)")
            #expect(abs(step.scalePenalty - settings[6]) < 1e-12, "step \(i)")
            let density: Double = step.density == .structure ? 2 : step.density == .split ? (step.prunes ? 4 : 3) : 0
            #expect(density == event?[0] ?? 0 && step.fadesOpacity == ((event?[1] ?? 0) != 0) && step.prunes == ((event?[2] ?? 0) == 1), "step \(i)")
            #expect(step.startsAverage == ((event?[3] ?? 0) != 0), "step \(i)")
        }
    }
}

@Suite struct LongerRecipeTests {
    @Test func aLongerPlanHasTheSameEventsAndMoreViews() {
        let short = Recipe.quality.plan, long = Recipe.quality.stretched(by: 3).plan
        #expect(long.count == 3 * (short.count - 1) + 1)
        for i in 1..<short.count - 1 {
            let a = short[i], b = long[3 * i]
            #expect(a.density == b.density && a.fadesOpacity == b.fadesOpacity && a.prunes == b.prunes && a.startsAverage == b.startsAverage, "step \(i)")
            #expect(a.views == b.views && a.reduction == b.reduction && a.degree == b.degree && a.collectsDetail == b.collectsDetail && a.collectsGradients == b.collectsGradients, "step \(i)")
        }
        #expect(long.filter(\.changesModel).count == short.filter(\.changesModel).count && long.filter(\.collectsDetail).count == short.filter(\.collectsDetail).count)
        let views = { (plan: [Recipe.Step]) in plan[1..<plan.count - 1].reduce(0) { $0 + $1.views } }
        #expect(abs(views(long) - 3 * views(short)) < 32)
    }
}

@Suite struct ScoreTests {
    /// Against windows summed one by one, on an image with more rows than a strip.
    @Test func ssimIsThatOfTheWholeWindow() {
        var random = SmallRandom(state: 4)
        let w = 23, h = 70, x = (0..<w * h).map { _ in SIMD4<UInt8>.random(in: 0...255, using: &random) }
        let y = x.map { v in SIMD4<UInt8>(v.x / 4 * 3 + .random(in: 0...60, using: &random), v.y / 2, v.z / 4 * 3 + 60, 255) }
        let raw = (-5...5).map { exp(-Double($0 * $0) / 4.5) }, taps = raw.map { $0 / raw.reduce(0, +) }
        var total = 0.0, error = 0.0
        for c in 0..<3 { for j in 0..<h { for i in 0..<w {
            var a = 0.0, b = 0.0, aa = 0.0, bb = 0.0, ab = 0.0
            for v in -5...5 { for u in -5...5 where i + u >= 0 && i + u < w && j + v >= 0 && j + v < h {
                let t = taps[u + 5] * taps[v + 5], p = Double(x[(j + v) * w + i + u][c]) / 255, q = Double(y[(j + v) * w + i + u][c]) / 255
                a += t * p; b += t * q; aa += t * p * p; bb += t * q * q; ab += t * p * q
            } }
            total += (2 * a * b + 1e-4) * (2 * (ab - a * b) + 9e-4) / ((a * a + b * b + 1e-4) * (aa - a * a + bb - b * b + 9e-4))
            let d = Double(x[j * w + i][c]) / 255 - Double(y[j * w + i][c]) / 255
            error += d * d
        } } }
        let score = Score(Photo(width: w, height: h, pixels: x), Photo(width: w, height: h, pixels: y)), values = Double(3 * w * h)
        #expect(abs(score.ssim - total / values) < 1e-4 && abs(score.psnr + 10 * log10(error / values)) < 1e-3)
    }
}

@Suite struct PhotoStreamTests {
    /// Photos of 1 to 4 pixels that say which one they are, in more steps than the stream keeps.
    private func photo(_ i: Int) -> Photo { Photo(width: i + 1, height: 1, pixels: Array(repeating: SIMD4(UInt8(i), 0, 0, 255), count: i + 1)) }

    @Test func eachStepFindsItsPhotos() throws {
        let steps = (0..<20).map { [$0 % 4, ($0 + 1) % 4] }, stream = try PhotoStream(Pipeline(), steps: steps, sizes: [1, 2, 3, 4], ahead: 4) { photo($0) }
        for (k, step) in steps.enumerated() {
            let (photos, starts) = try stream.take(k), pixels = photos.contents().bindMemory(to: SIMD4<UInt8>.self, capacity: 8)
            for (i, start) in zip(step, starts) { #expect((0...i).allSatisfy { pixels[Int(start) + $0].x == UInt8(i) }) }
            stream.finished(k)
        }
    }

    @Test func aPhotoThatCannotBeReadStopsTheTraining() throws {
        struct Unreadable: Error {}
        let stream = try PhotoStream(Pipeline(), steps: [[0], [1]], sizes: [1, 2]) { i in if i == 1 { throw Unreadable() }; return photo(i) }
        #expect(throws: Unreadable.self) { _ = try stream.take(1) }
    }
}

@Suite struct GeometryTests {
    @Test func neighboursAreTheNearestThree() {
        var random = SmallRandom(state: 1)
        let points = (0..<700).map { _ in SIMD3<Float>.random(in: -1...1, using: &random) }
        let found = meanSquaredNeighbourDistance(points)
        for i in points.indices {
            let nearest = points.indices.filter { $0 != i }.map { simd_distance_squared(points[$0], points[i]) }.sorted().prefix(3)
            #expect(abs(found[i] - nearest.reduce(0, +) / 3) < 1e-6)
        }
    }

    @Test func detailFollowsTheWavelength() {
        func detail(_ wavelength: Float) -> Float {
            let pixels = (0..<96 * 128).map { i -> SIMD4<UInt8> in
                let v = UInt8(127.5 + 100 * sin(2 * .pi * Float(i % 128) / wavelength))
                return SIMD4(v, v, v, 255)
            }
            let map = StructureTensor.detail(of: Photo(width: 128, height: 96, pixels: pixels))
            return map[48 * 128 + 64]
        }
        #expect(detail(4) > detail(8) && detail(8) > detail(24))
        #expect(detail(4) <= 1.01 && detail(24) > 0.2)
    }

    @Test func childrenFillTheirParent() {
        var cells: [SIMD3<Int32>] = []
        DensityControl.forEachChild(SIMD3(3, 2, 1), keep: (1 << 27) - 1) { cells.append($0) }
        #expect(cells.count == 6)
        cells = []
        // Two children along x are in the first and the last third: the middle part has none.
        DensityControl.forEachChild(SIMD3(2, 1, 1), keep: 1 << (9 * 2 + 3 + 1)) { cells.append($0) }
        #expect(cells == [SIMD3(1, 0, 0)])
    }

    /// Truck: the cameras are for photos of 1957x1091, and the photos are 979x546.
    @Test func cameraFollowsTheSizeOfThePhoto() {
        let camera = Camera(name: "", width: 1957, height: 1091, fx: 1163, fy: 1156, cx: 978.5, cy: 545.5, rotation: .init(1), translation: .zero).resized(979, 546)
        #expect(camera.width == 979 && camera.height == 546)
        #expect(abs(camera.cx - 489.5) < 1e-3 && abs(camera.cy - 273) < 1e-3)
        #expect(abs(camera.fx - 1163 * 979 / 1957) < 1e-3 && abs(camera.fy - 1156 * 546 / 1091) < 1e-3)
    }

    /// With room for 3 more splats, the 3 with the largest gradients split and the others stay whole.
    @Test func splitsStopAtTheLimit() throws {
        let device = try #require(MTLCreateSystemDefaultDevice()), splats = Splats(device, capacity: 40), spare = Splats(device, capacity: 40)
        splats.count = 10
        for i in 0..<10 {
            splats[.position][3 * i] = Float(i)
            splats[.rotation][4 * i] = 1
            splats[.scale][3 * i + 1] = 1  // The halves move along y, so x still tells their parent.
            splats.statistics.values[i] = Statistics(gradient: 0, absolute: Float(1 + (7 * i) % 10), views: 1, seen: 1)
        }
        var recipe = Recipe.quality, step = Recipe.Step()
        recipe.maximumSplats = 13
        step.density = .split
        var control = DensityControl(recipe: recipe, extent: 1)
        let (after, outcome) = try control.run(step, iteration: 80, splats, spare: spare)
        #expect(outcome.parents == 3 && after.count == 13)
        // The gradients of splats 1, 4 and 7 are 8, 9 and 10.
        #expect((0..<after.count).map { Int(after.position($0).x) } == [0, 1, 1, 2, 3, 4, 4, 5, 6, 7, 7, 8, 9])
    }

    @Test func aCameraFarFromTheOthersDoesNotMakeTheSceneLarger() {
        let ring = (0..<40).map { i in SIMD3<Float>(cos(Float(i) * .pi / 20), 0.1, sin(Float(i) * .pi / 20)) }
        #expect(abs(Dataset.extent(ring) - 1.1) < 1e-3)
        #expect(abs(Dataset.extent(ring + [SIMD3(0, 0, 85), SIMD3(40, 0, 60)]) - 1.1) < 1e-3)
    }

    @Test func reducingKeepsAFlatPhotoFlat() {
        let photo = Photo(width: 979, height: 546, pixels: Array(repeating: SIMD4(10, 100, 200, 255), count: 979 * 546)).reduced(by: 8)
        #expect(photo.width == 122 && photo.height == 68 && Photo.size(979, 546, reducedBy: 8) == (122, 68))
        #expect(photo.pixels.allSatisfy { $0.x == 10 && $0.y == 100 && $0.z == 200 })
    }
}

/// These need the GPU, for well under a second.
@Suite(.serialized) struct GPUTests {
    static let width = 72, height = 56

    struct Scene {
        var pipeline: Pipeline, splats: Splats, renderer: Renderer, cameras: [Camera], targets: Targets, photos: [[SIMD4<UInt8>]]
        init(splatCount: Int = 60, width: Int = GPUTests.width, spread: ClosedRange<Float> = -2.2 ... -1.2, minimumAlpha: Float = 1.0 / 256, standard: Bool = false) throws {
            var random = SmallRandom(state: 7)
            let height = GPUTests.height
            pipeline = try Pipeline(minimumAlpha: minimumAlpha, standard: standard)
            splats = Splats(pipeline.device, capacity: splatCount)
            splats.count = splatCount
            for i in 0..<splatCount {
                for k in 0..<3 {
                    splats[.position][3 * i + k] = .random(in: -1.2...1.2, using: &random)
                    splats[.scale][3 * i + k] = .random(in: spread, using: &random)
                    splats[.base][3 * i + k] = .random(in: -0.5...1.5, using: &random)
                }
                for k in 0..<4 { splats[.rotation][4 * i + k] = .random(in: -1...1, using: &random) }
                for k in 0..<45 { splats[.rest][45 * i + k] = .random(in: -0.15...0.15, using: &random) }
                splats[.opacity][i] = .random(in: -2...1, using: &random)
            }
            cameras = [Float(0), 0.7].map { angle in
                let r = simd_float3x3(simd_quatf(angle: angle, axis: simd_normalize(SIMD3(0.2, 1, 0.1))))
                return Camera(name: "", width: width, height: height, fx: 70, fy: 74, cx: Float(width) / 2 + 1.5, cy: Float(height) / 2 - 2, rotation: r, translation: SIMD3(0.1, -0.05, 4))
            }
            photos = cameras.map { _ in (0..<width * height).map { _ in SIMD4(.random(in: 0...255, using: &random), .random(in: 0...255, using: &random), .random(in: 0...255, using: &random), 255) } }
            let buffer = try pipeline.buffer(4 * 2 * width * height)
            for (i, photo) in photos.enumerated() { photo.withUnsafeBytes { (buffer.contents() + 4 * i * width * height).copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
            targets = Targets(photos: buffer, starts: [0, UInt32(width * height)])
            renderer = Renderer(pipeline, try Workspace(pipeline, splats: 2 * splatCount, pairs: 1 << 20, pixels: 2 * width * height, tiles: 4096))
        }
        var views: [ViewData] { cameras.map { ViewData($0, width: $0.width, height: $0.height) } }
        var uniforms: Uniforms {
            var u = Uniforms()
            (u.width, u.height, u.degree, u.dssim, u.l2, u.step) = (UInt32(cameras[0].width), UInt32(cameras[0].height), 3, 0.6, 5, 1)
            return u
        }
        func run(_ u: Uniforms, targets: Targets?, statistics: Bool = false) throws -> UnsafeMutablePointer<UInt32> {
            let commands = pipeline.queue.makeCommandBuffer()!, counters = try pipeline.buffer(4 * Pipeline.counterWords)
            try renderer.encode(commands, splats, views, u, counters: counters, targets: targets, statistics: statistics)
            commands.commit()
            commands.waitUntilCompleted()
            #expect(commands.error == nil)
            let words = counters.contents().bindMemory(to: UInt32.self, capacity: Pipeline.counterWords)
            #expect(words[7] == 0 && words[3] == 0)
            return words
        }
        var image: [SIMD4<Float>] {
            let n = 2 * cameras[0].width * cameras[0].height
            return Array(UnsafeBufferPointer(start: renderer.workspace.image.contents().bindMemory(to: SIMD4<Float>.self, capacity: n), count: n))
        }

        /// The loss as InstantGS defines it, in double precision.
        func loss(_ u: Uniforms) throws -> Double {
            _ = try run(u, targets: nil)
            let image = image, w = cameras[0].width, h = cameras[0].height, taps = [0.307801329123, 0.384397341753, 0.307801329123]
            var total = 0.0
            for v in 0..<2 { for c in 0..<3 {
                func x(_ i: Int, _ j: Int) -> Double { Double(image[v * w * h + j * w + i][c]) }
                func y(_ i: Int, _ j: Int) -> Double { Double(photos[v][j * w + i][c]) / 255 }
                var sum = 0.0
                for j in 0..<h { for i in 0..<w {
                    var mx = 0.0, my = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
                    for b in -1...1 { for a in -1...1 where i + a >= 0 && i + a < w && j + b >= 0 && j + b < h {
                        let t = taps[a + 1] * taps[b + 1], p = x(i + a, j + b), q = y(i + a, j + b)
                        mx += t * p; my += t * q; xx += t * p * p; yy += t * q * q; xy += t * p * q
                    } }
                    let ssim = (2 * mx * my + 1e-4) * (2 * (xy - mx * my) + 9e-4) / ((mx * mx + my * my + 1e-4) * (xx - mx * mx + yy - my * my + 9e-4))
                    let d = x(i, j) - y(i, j)
                    sum += Double(1 - u.dssim) * abs(d) + Double(u.dssim) * (1 - ssim) + Double(u.l2) * d * d
                } }
                total += sum / Double(3 * w * h)
            } }
            return total
        }
    }

    /// Against a renderer that sorts all the splats and visits all the pixels.
    @Test(arguments: [72, 420], [false, true]) func imageIsThatOfASimpleRenderer(width: Int, standard: Bool) throws {
        let scene = try Scene(splatCount: 300, width: width, spread: -4.5 ... -1.5, standard: standard), h = Self.height
        _ = try scene.run(scene.uniforms, targets: nil)
        let image = scene.image, splats = scene.splats
        for (v, camera) in scene.cameras.enumerated() {
            struct Flat { var mean: SIMD2<Double>, a, b, c, opacity, depth: Double; var color: SIMD3<Double> }
            var flats: [Flat] = []
            for i in 0..<splats.count {
                let p = splats.position(i), q = (0..<4).map { splats[.rotation][4 * i + $0] }
                let r = simd_float3x3(simd_quatf(ix: q[1], iy: q[2], iz: q[3], r: q[0]).normalized), at = camera.rotation * p + camera.translation
                var m = camera.rotation * r
                for k in 0..<3 { m[k] *= exp(splats[.scale][3 * i + k]) }
                let limit = SIMD2(1.3 * Float(camera.width) / (2 * camera.fx), 1.3 * Float(h) / (2 * camera.fy)), ratio = simd_clamp(SIMD2(at.x, at.y) / at.z, -limit, limit)
                var c = SIMD3<Double>()
                for k in 0..<3 {
                    let x = Double(camera.fx / at.z * (m[k].x - ratio.x * m[k].z)), y = Double(camera.fy / at.z * (m[k].y - ratio.y * m[k].z))
                    c += SIMD3(x * x, x * y, y * y)
                }
                let bare = c.x * c.z - c.y * c.y, variance = standard ? 0.3 : 0.1, xx = c.x + variance, yy = c.z + variance, det = xx * yy - c.y * c.y
                let mean = SIMD2(Double(camera.fx * at.x / at.z + camera.cx - 0.5), Double(camera.fy * at.y / at.z + camera.cy - 0.5))
                let opacity = min(1 / (1 + exp(-Double(splats[.opacity][i]))) * (standard ? 1 : (max(bare, 1e-6) / det).squareRoot()), 255.0 / 256)
                flats.append(Flat(mean: mean, a: yy / det, b: -c.y / det, c: xx / det, opacity: opacity, depth: Double(at.z), color: color(splats, i, simd_normalize(p - camera.centre))))
            }
            flats.sort { $0.depth < $1.depth }
            var worst = 0.0
            for y in 0..<h { for x in 0..<camera.width {
                var t = 1.0, sum = SIMD3<Double>()
                for f in flats {
                    let d = f.mean - SIMD2(Double(x), Double(y)), alpha = f.opacity * exp(-0.5 * (f.a * d.x * d.x + 2 * f.b * d.x * d.y + f.c * d.y * d.y))
                    if t < 1.0 / 8192 || alpha < 1.0 / 256 { continue }
                    sum += alpha * t * f.color
                    t *= 1 - alpha
                }
                let got = image[v * camera.width * h + y * camera.width + x]
                worst = max(worst, abs(Double(got.x) - sum.x), abs(Double(got.y) - sum.y), abs(Double(got.z) - sum.z), abs(Double(got.w) - t))
            } }
            #expect(worst < 0.006, "view \(v)")  // One splat at the threshold of 1/256 may be on either side.
        }
    }

    /// More splats in view than there is memory for: the step says so, and leaves the model as it is.
    @Test func aStepWithoutRoomChangesNothing() throws {
        let scene = try Scene(), start = (0..<180).map { scene.splats[.position][$0] }, commands = scene.pipeline.queue.makeCommandBuffer()!
        let counters = try scene.pipeline.buffer(4 * Pipeline.counterWords)
        let small = Renderer(scene.pipeline, try Workspace(scene.pipeline, splats: 50, slots: 120, pairs: 1 << 20, pixels: 2 * Self.width * Self.height, tiles: 4096))
        var u = scene.uniforms
        u.rateMean = 1
        try small.encode(commands, scene.splats, scene.views, u, counters: counters, targets: scene.targets)
        commands.commit()
        commands.waitUntilCompleted()
        let words = counters.contents().bindMemory(to: UInt32.self, capacity: Pipeline.counterWords)
        #expect(words[7] == 1 && words[0] > 50)
        #expect((0..<180).map { scene.splats[.position][$0] } == start)
    }

    /// A splat at 0.1 from the first camera: viewers draw it, so training for them must see it.
    @Test(arguments: [false, true]) func splatsNearTheCameraAreDrawnForViewers(standard: Bool) throws {
        let scene = try Scene(splatCount: 1, standard: standard)
        for (k, v) in [Float(-0.1), 0.05, -3.9].enumerated() { scene.splats[.position][k] = v; scene.splats[.scale][k] = -3 }
        _ = try scene.run(scene.uniforms, targets: nil)
        let transmittance = scene.image[(Self.height / 2 - 2) * Self.width + Self.width / 2 + 1].w
        #expect(standard ? transmittance < 0.95 : transmittance == 1)
    }

    private func color(_ splats: Splats, _ i: Int, _ d: SIMD3<Float>) -> SIMD3<Double> {
        let x = Double(d.x), y = Double(d.y), z = Double(d.z)
        let basis = [
            -0.4886025119 * y, 0.4886025119 * z, -0.4886025119 * x, 1.0925484306 * x * y, -1.0925484306 * y * z, 0.3153915653 * (3 * z * z - 1), -1.0925484306 * x * z,
            0.5462742153 * (x * x - y * y), -0.5900435899 * y * (3 * x * x - y * y), 2.8906114426 * x * y * z, -0.4570457995 * y * (5 * z * z - 1),
            0.3731763326 * z * (5 * z * z - 3), -0.4570457995 * x * (5 * z * z - 1), 1.4453057213 * z * (x * x - y * y), -0.5900435899 * x * (x * x - 3 * y * y),
        ]
        var c = SIMD3<Double>()
        for k in 0..<3 {
            c[k] = 0.5 + 0.2820947918 * Double(splats[.base][3 * i + k])
            for (j, b) in basis.enumerated() { c[k] += b * Double(splats[.rest][45 * i + 3 * j + k]) }
            c[k] = max(c[k], 0)
        }
        return c
    }

    /// The gradients along random directions of each group of parameters, against differences of the loss.
    /// The first moments of a step without memory (beta1 = 0) are the gradients. InstantGS leaves two things out of them: the
    /// edge where a splat is cut at 1/256, and the opacity that the filter takes from small splats. So here nothing is cut
    /// and the splats are large.
    @Test(arguments: [Splats.Group.position, .scale, .rotation, .opacity, .base, .rest])
    func gradientsAreThoseOfTheLoss(group: Splats.Group) throws {
        let scene = try Scene(splatCount: 25, spread: -1.4 ... -0.6, minimumAlpha: 1e-7), u = scene.uniforms
        _ = try scene.run(u, targets: scene.targets)
        let values = scene.splats[group], count = Splats.widths[group.rawValue] * scene.splats.count
        let gradient = (0..<count).map { Double(scene.splats.first[group.rawValue].values[$0]) }, start = Array(values[0..<count])
        var random = SmallRandom(state: 3)
        for _ in 0..<3 {
            // Half along the gradient, so that the slope is well above the noise of single precision.
            let size = gradient.reduce(0) { $0 + $1 * $1 }.squareRoot()
            let direction = gradient.map { $0 / size + 0.5 * Double.random(in: -1...1, using: &random) / Double(count).squareRoot() }
            let h = group == .rest || group == .base ? 0.02 : 0.004
            func loss(_ step: Double) throws -> Double {
                for i in 0..<count { values[i] = start[i] + Float(step * direction[i]) }
                return try scene.loss(u)
            }
            let slope = try (loss(h) - loss(-h)) / (2 * h), expected = zip(gradient, direction).reduce(0) { $0 + $1.0 * $1.1 }
            for i in 0..<count { values[i] = start[i] }
            #expect(abs(slope - expected) < 0.005 * abs(expected), "\(group): \(slope) against \(expected)")
        }
    }

    /// With many splats on a tile the lists must still be sorted, and none may be lost.
    @Test func longListsAreSorted() throws {
        let scene = try Scene(splatCount: 6000, spread: -5 ... -3.5)
        let counters = try scene.run(scene.uniforms, targets: nil), depths = scene.renderer.workspace.depths.contents().bindMemory(to: SIMD2<Float>.self, capacity: 12000)
        let starts = scene.renderer.workspace.tileStarts.contents().bindMemory(to: UInt32.self, capacity: 4096), lists = scene.renderer.workspace.tileCounts.contents().bindMemory(to: UInt32.self, capacity: 4096)
        let sorted = scene.renderer.workspace.sorted.contents().bindMemory(to: UInt32.self, capacity: 1 << 20), tiles = 9 * 7 * 2
        var total = 0, worst: Float = 0
        for tile in 0..<tiles {
            let list = (0..<Int(lists[tile])).map { sorted[Int(starts[tile]) + $0] }
            #expect(Set(list).count == list.count)
            total += list.count
            for (a, b) in zip(list, list.dropFirst()) { worst = max(worst, depths[Int(a)].x / depths[Int(b)].x - 1) }
        }
        #expect(total == Int(counters[1]) && Int(counters[2]) > 256)
        #expect(worst < 2e-5)
    }
}
