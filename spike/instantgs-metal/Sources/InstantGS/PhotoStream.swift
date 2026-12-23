import Foundation
import Metal

/// The photos of the steps at full size, read from disk a few steps ahead: all of them in memory would be gigabytes.
final class PhotoStream: @unchecked Sendable {
    private struct Slot: @unchecked Sendable { let photos: any MTLBuffer, loading = DispatchGroup() }
    private let steps: [[Int]], sizes: [Int], load: @Sendable (Int) throws -> Photo
    private let slots: [Slot], lock = NSLock()
    private var failure: (any Error)?

    /// `steps`: the photos of each step, in the order of the steps. `sizes`: the pixels of each photo.
    init(_ pipeline: Pipeline, steps: [[Int]], sizes: [Int], ahead: Int = 6, load: @escaping @Sendable (Int) throws -> Photo) throws {
        (self.steps, self.sizes, self.load) = (steps, sizes, load)
        let most = steps.map { $0.reduce(0) { $0 + sizes[$1] } }.max() ?? 0
        slots = try (0..<min(ahead, steps.count)).map { _ in Slot(photos: try pipeline.buffer(4 * most)) }
        for step in slots.indices { read(step) }
    }

    private func starts(_ step: Int) -> [UInt32] {
        var total = 0
        return steps[step].map { photo in
            defer { total += sizes[photo] }
            return UInt32(total)
        }
    }

    private func read(_ step: Int) {
        let slot = slots[step % slots.count]
        for (photo, start) in zip(steps[step], starts(step)) {
            DispatchQueue.global(qos: .userInitiated).async(group: slot.loading) { [self] in
                do {
                    let pixels = try load(photo).pixels
                    guard pixels.count == sizes[photo] else { throw Dataset.DatasetError.invalid("photo \(photo) has \(pixels.count) pixels, not \(sizes[photo])") }
                    pixels.withUnsafeBytes { (slot.photos.contents() + 4 * Int(start)).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                } catch { lock.withLock { failure = error } }
            }
        }
    }

    /// The photos of a step, once they are there. They stay until `finished`.
    func take(_ step: Int) throws -> (photos: any MTLBuffer, starts: [UInt32]) {
        let slot = slots[step % slots.count]
        slot.loading.wait()
        if let failure = lock.withLock({ failure }) { throw failure }
        return (slot.photos, starts(step))
    }

    /// The GPU is done with a step: its place is for a later one.
    func finished(_ step: Int) { if step + slots.count < steps.count { read(step + slots.count) } }
}
