import Foundation
import Metal
import Testing
@testable import InstantGS

/// Time and a fingerprint of the density events on 2 million made-up splats, to compare before and after a change. No GPU work.
/// Runs with DENSITY_SPEED=1, and `-c release -Xswiftc -enable-testing` for the timings.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DENSITY_SPEED"] != nil)) struct DensitySpeed {
    @Test func events() throws {
        let device = MTLCreateSystemDefaultDevice()!, n = 2_000_000
        let a = Splats(device, capacity: 3_200_000), b = Splats(device, capacity: 3_200_000)
        var random = SmallRandom(state: 5)
        func u() -> Float { Float(random.next() >> 40) / Float(1 << 24) }
        a.count = n
        for i in 0..<n {
            for k in 0..<3 { a[.position][3 * i + k] = u() * 10; a[.scale][3 * i + k] = -6 + 3 * u(); a[.base][3 * i + k] = u() }
            for k in 0..<4 { a[.rotation][4 * i + k] = u() - 0.5 }
            for k in 0..<45 { a[.rest][45 * i + k] = Float(k) * 0.001 }
            a[.opacity][i] = -6 + 9 * u()
            a.second[3].values[i] = u() * 1e-6
            let views = UInt32(1 + random.next() % 20)
            a.statistics.values[i] = Statistics(gradient: u() * 2e-4 * Float(views), absolute: u() * 1.2e-3 * Float(views), views: views, seen: UInt32(random.next() % 50 == 0 ? 0 : 1))
            a.details.values[i] = DetailCounts(views: 10, high: UInt16(random.next() % 11), low: UInt16(random.next() % 10), split: (2, 1, UInt16(1 + random.next() % 3)))
            for k in 0..<27 { a.probes.values[27 * i + k] = ProbeCount(seen: 5, high: UInt16(random.next() % 6)); a.probeLoss.values[27 * i + k] = u() }
        }
        var recipe = Recipe.qualityTanksAndTemples
        recipe.maximumSplats = 2_800_000
        var control = DensityControl(recipe: recipe, extent: 6), current = a, other = b
        var structure = Recipe.Step(), split = Recipe.Step(), fade = Recipe.Step()
        structure.density = .structure; structure.prunes = true; split.density = .split; fade.fadesOpacity = true; fade.prunes = true
        for (name, step, iteration) in [("split", split, 480), ("fade", fade, 450), ("structure", structure, 500)] {
            if name == "structure" {  // The statistics that the split has cleared.
                for i in 0..<current.count { current.statistics.values[i] = Statistics(gradient: Float(i % 97) * 4e-6, absolute: Float(i % 89) * 6e-6, views: 1, seen: i % 50 == 0 ? 0 : 1); current.second[3].values[i] = Float(i % 1009) * 1e-9
                    if current.details.values[i].views == 0 { current.details.values[i] = DetailCounts(views: 10, high: UInt16(i % 11), low: 1, split: (2, 2, 1)); for k in 0..<27 { current.probes.values[27 * i + k] = ProbeCount(seen: 5, high: UInt16((i + k) % 6)); current.probeLoss.values[27 * i + k] = Float((i * k) % 7) } } }
            }
            let start = ContinuousClock.now, result = try control.run(step, iteration: iteration, current, spare: other)
            let time = ContinuousClock.now - start
            if result.splats !== current { other = current; current = result.splats }
            var hash: UInt64 = 14695981039346656037
            func add(_ x: UInt32) { hash = (hash ^ UInt64(x)) &* 1099511628211 }
            for i in 0..<current.count {
                for g in Splats.widths.indices { for k in 0..<Splats.widths[g] where g < 5 { add(current.parameters[g].values[Splats.widths[g] * i + k].bitPattern) } }
                add(current.second[3].values[i].bitPattern); add(UInt32(bitPattern: current.momentStart[i])); add(current.statistics.values[i].views); add(UInt32(current.probes.values[27 * i].seen))
            }
            print("DENSITY \(name): \(time), \(result.outcome), hash \(hash)")
        }
    }
}
