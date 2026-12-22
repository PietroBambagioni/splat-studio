import CTurboJPEG
import Foundation
import Metal
import Synchronization

public enum SIFTExtractorError: Error, Equatable, LocalizedError {
    case noDevice
    case allocationFailed
    case commandFailed(String)
    case tooManyExtrema(Int)

    public var errorDescription: String? {
        switch self {
        case .noDevice: "No Metal device is available for feature extraction."
        case .allocationFailed: "The GPU could not allocate memory for feature extraction."
        case .commandFailed(let message): "GPU feature extraction failed: \(message)"
        case .tooManyExtrema(let count): "The image has too many candidate features (\(count))."
        }
    }
}

/// SIFT features on the GPU, as COLMAP 4.2.1's CPU extractor computes them with its defaults
/// (VLFeat's `sift.c`): image reduced to 3200 px, upsampled 2×, 4 octaves of 3 levels, peak threshold 0.02 / 3, edge
/// threshold 10, up to 2 orientations, RootSIFT in uint8, features in COLMAP's order.
///
/// The GPU builds the Gaussian pyramid, finds extrema, assigns orientations and describes; the
/// sub-pixel refinement stays on the CPU, in double precision as in VLFeat. The three stages wait
/// for each other, so a batch keeps `framesInFlight` images going: one at a time takes twice as long,
/// and more than four gain a few percent for more memory (see `DECISIONS.md`).
final class SIFTExtractor: Sendable {
    /// 8-bit RGBX pixels in tight rows. Grey is computed on the GPU, with COLMAP's weights.
    struct Image: Sendable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    struct Keypoint: Equatable, Sendable {
        /// Pixels, with the centre of the first one at (0.5, 0.5).
        var x: Float
        var y: Float
        var scale: Float
        var orientation: Float
    }

    struct Features: Equatable, Sendable {
        var keypoints: [Keypoint] = []
        /// Row-major, 128 values per keypoint.
        var descriptors: [UInt8] = []
    }

    static let framesInFlight = 4

    private static let octaves = 4
    private static let levels = 3  // Per octave; each takes `levels` + 3 Gaussians.
    private static let peakThreshold = 0.02 / 3
    private static let edgeThreshold = 10.0
    private static let levelRatio = pow(2, 1 / Double(levels))
    /// Sigma of level 0 of an octave, the second of its Gaussians.
    private static let baseSigma = 1.6 * levelRatio

    /// One octave of the pyramid: `levels` + 3 Gaussians one after the other, from `offset` floats on.
    private struct Octave {
        let width: Int
        let height: Int
        let offset: Int
        var size: Int { width * height }
        func gaussian(_ index: Int) -> Int { offset + index * size }
    }

    /// Buffers for images of one size, reused by the next image of the same size.
    private final class Workspace: @unchecked Sendable {  // Used by one image at a time.
        let width: Int
        let height: Int
        let octaves: [Octave]
        let pyramid: any MTLBuffer
        let temporary: any MTLBuffer
        let extrema: any MTLBuffer
        let extremaCount: any MTLBuffer
        let extremaCapacity: Int

        init(device: any MTLDevice, width: Int, height: Int) throws {
            var octaves: [Octave] = []
            var floats = 0
            for index in 0..<SIFTExtractor.octaves {
                let octave = Octave(width: (2 * width) >> index, height: (2 * height) >> index, offset: floats)
                guard octave.width >= 3, octave.height >= 3 else { break }  // Extrema need neighbours.
                octaves.append(octave)
                floats += (SIFTExtractor.levels + 3) * octave.size
            }
            // Two extrema of a level cannot touch, and blurred levels have far fewer than that allows.
            let base = 4 * width * height
            extremaCapacity = max(base / 8, 1024)
            guard let pyramid = device.makeBuffer(length: max(floats, 1) * 4, options: .storageModeShared),
                  let temporary = device.makeBuffer(length: base * 4, options: .storageModePrivate),
                  let extrema = device.makeBuffer(
                    length: extremaCapacity * MemoryLayout<Extremum>.stride, options: .storageModeShared),
                  let extremaCount = device.makeBuffer(length: 4, options: .storageModeShared)
            else { throw SIFTExtractorError.allocationFailed }
            (self.width, self.height, self.octaves) = (width, height, octaves)
            (self.pyramid, self.temporary, self.extrema, self.extremaCount) = (pyramid, temporary, extrema, extremaCount)
        }
    }

    // Mirrored in `SIFTKernels.source`.
    private struct Size { var width, height: Int32 }
    private struct Reduction { var width, height, toWidth, toHeight: Int32 }
    private struct Filter { var width, height, radius, vertical: Int32 }
    private struct Search { var width, height: Int32; var level, capacity: UInt32; var threshold: Float }
    private struct Extremum { var x, y: UInt16; var level: UInt32 }
    private struct OctaveKeypoint { var x, y, sigma, angle: Float; var offset: UInt32; var width, height: Int32 }

    private let maxFeatures: Int
    private let maxImageSize: Int
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let reduce, upsample, downsample, convolve, findExtrema, orient, describe: any MTLComputePipelineState
    private let workspaces = Mutex<[Workspace]>([])

    /// Above `maxFeatures` keypoints, COLMAP drops the finest levels, whole. Images with a side longer
    /// than `maxImageSize` are reduced first; keypoints refer to the full image all the same.
    init(maxFeatures: Int = 8192, maxImageSize: Int = 3200) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SIFTExtractorError.noDevice
        }
        let options = MTLCompileOptions()
        options.mathMode = .safe  // Comparisons and rounding must match VLFeat's.
        let library = try device.makeLibrary(source: SIFTKernels.source, options: options)
        func pipeline(_ name: String) throws -> any MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        (self.maxFeatures, self.maxImageSize, self.device, self.queue) = (maxFeatures, maxImageSize, device, queue)
        reduce = try pipeline("reduce")
        upsample = try pipeline("upsample")
        downsample = try pipeline("downsample")
        convolve = try pipeline("convolve")
        findExtrema = try pipeline("findExtrema")
        orient = try pipeline("orient")
        describe = try pipeline("describe")
    }

    /// Extracts images 0..<count, `framesInFlight` at a time. `load` runs on several threads at once;
    /// `receive` gets each image's features once, one call at a time, in the order they are ready.
    func extract(
        count: Int, load: @escaping @Sendable (Int) throws -> Image, receive: (Int, Features) throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: (Int, Features).self) { group in
            var next = 0
            func addNext() {
                guard next < count else { return }
                let index = next
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try await self.extract(try load(index)))
                }
            }
            for _ in 0..<Self.framesInFlight { addNext() }
            while let (index, features) = try await group.next() {
                addNext()
                try receive(index, features)
            }
        }
    }

    func extract(_ image: Image) async throws -> Features {
        let reduction = min(Double(maxImageSize) / Double(max(image.width, image.height)), 1)
        let width = Int((Double(image.width) * reduction).rounded())
        let height = Int((Double(image.height) * reduction).rounded())
        let reused = workspaces.withLock { free in
            free.firstIndex { $0.width == width && $0.height == height }.map { free.remove(at: $0) }
        }
        let workspace = try reused ?? Workspace(device: device, width: width, height: height)
        defer {
            workspaces.withLock { free in
                free.append(workspace)
                if free.count > Self.framesInFlight { free.removeFirst() }
            }
        }
        guard !workspace.octaves.isEmpty else { return Features() }

        try await buildPyramid(of: image, in: workspace)
        let keypoints = kept(try refinedExtrema(in: workspace))
        guard !keypoints.isEmpty else { return Features() }

        // One row per orientation, so up to two per keypoint.
        let angles: [SIMD2<Float>] = try await run(orient, keypoints.map(\.inOctave), in: workspace, outputs: 1)
        let oriented = zip(keypoints, angles).flatMap { keypoint, angles in
            [angles.x, angles.y].filter { $0 >= 0 }.map { angle in
                var keypoint = keypoint
                keypoint.inOctave.angle = angle
                return keypoint
            }
        }
        guard !oriented.isEmpty else { return Features() }
        let toFull = SIMD2(Float(image.width) / Float(width), Float(image.height) / Float(height))
        return Features(
            keypoints: oriented.map { keypoint in
                let scale = keypoint.octaveScale, k = keypoint.inOctave
                return Keypoint(
                    x: (k.x * scale + 0.5) * toFull.x, y: (k.y * scale + 0.5) * toFull.y,
                    // The rounded sides make the two ratios differ a little. COLMAP too takes their mean.
                    scale: k.sigma * scale * (toFull.x + toFull.y) / 2, orientation: k.angle)
            },
            descriptors: try await run(describe, oriented.map(\.inOctave), in: workspace, outputs: 128))
    }

    // MARK: Pyramid and extrema

    private func buildPyramid(of image: Image, in workspace: Workspace) async throws {
        precondition(image.pixels.count == image.width * image.height * 4)
        guard var pixels = device.makeBuffer(bytes: image.pixels, length: image.pixels.count, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw SIFTExtractorError.allocationFailed }
        workspace.extremaCount.contents().storeBytes(of: 0, as: UInt32.self)
        if (image.width, image.height) != (workspace.width, workspace.height) {
            guard let reduced = device.makeBuffer(length: workspace.width * workspace.height * 4, options: .storageModePrivate)
            else { throw SIFTExtractorError.allocationFailed }
            var reduction = Reduction(
                width: Int32(image.width), height: Int32(image.height),
                toWidth: Int32(workspace.width), toHeight: Int32(workspace.height))
            encoder.setComputePipelineState(reduce)
            encoder.setBytes(&reduction, length: MemoryLayout<Reduction>.stride, index: 0)
            encoder.setBuffer(pixels, offset: 0, index: 1)
            encoder.setBuffer(reduced, offset: 0, index: 2)
            dispatch(encoder, workspace.width, workspace.height)
            pixels = reduced
        }

        for (index, octave) in workspace.octaves.enumerated() {
            if index == 0 {
                var size = Size(width: Int32(workspace.width), height: Int32(workspace.height))
                encoder.setComputePipelineState(upsample)
                encoder.setBytes(&size, length: MemoryLayout<Size>.stride, index: 0)
                encoder.setBuffer(pixels, offset: 0, index: 1)
                encoder.setBuffer(workspace.pyramid, offset: 0, index: 2)
                dispatch(encoder, octave.width, octave.height)
                // The image counts as blurred by 0.5 px, 1 px once upsampled.
                blur(encoder, octave, from: 0, to: 0, sigma: (1.6 * 1.6 - 1).squareRoot(), in: workspace)
            } else {
                // The Gaussian with twice the sigma of this octave's first.
                let previous = workspace.octaves[index - 1]
                var size = Size(width: Int32(previous.width), height: Int32(previous.height))
                encoder.setComputePipelineState(downsample)
                encoder.setBytes(&size, length: MemoryLayout<Size>.stride, index: 0)
                encoder.setBuffer(workspace.pyramid, offset: previous.gaussian(Self.levels) * 4, index: 1)
                encoder.setBuffer(workspace.pyramid, offset: octave.offset * 4, index: 2)
                dispatch(encoder, octave.width, octave.height)
            }
            let step = Self.baseSigma * (1 - 1 / (Self.levelRatio * Self.levelRatio)).squareRoot()
            for gaussian in 0..<(Self.levels + 2) {
                blur(
                    encoder, octave, from: gaussian, to: gaussian + 1,
                    sigma: step * pow(Self.levelRatio, Double(gaussian)), in: workspace)
            }
            encoder.setComputePipelineState(findExtrema)
            encoder.setBuffer(workspace.extremaCount, offset: 0, index: 2)
            encoder.setBuffer(workspace.extrema, offset: 0, index: 3)
            for level in 0..<Self.levels {
                var search = Search(
                    width: Int32(octave.width), height: Int32(octave.height), level: UInt32(index * Self.levels + level),
                    capacity: UInt32(workspace.extremaCapacity), threshold: Float(0.8 * Self.peakThreshold))
                encoder.setBytes(&search, length: MemoryLayout<Search>.stride, index: 0)
                encoder.setBuffer(workspace.pyramid, offset: octave.gaussian(level) * 4, index: 1)
                dispatch(encoder, octave.width - 2, octave.height - 2)
            }
        }
        try await finish(commands, encoder)
    }

    /// `_vl_sift_smooth`: columns, then rows, with a filter cut at 4 sigma.
    private func blur(
        _ encoder: any MTLComputeCommandEncoder, _ octave: Octave, from: Int, to: Int, sigma: Double,
        in workspace: Workspace
    ) {
        let radius = max(Int((4 * sigma).rounded(.up)), 1)
        var taps = (-radius...radius).map { offset in
            let d = Float(offset) / Float(sigma)
            return Float(exp(-0.5 * Double(d * d)))
        }
        let sum = taps.reduce(0, +)
        taps = taps.map { $0 / sum }
        encoder.setComputePipelineState(convolve)
        encoder.setBytes(taps, length: taps.count * 4, index: 3)
        for vertical in [true, false] {
            var filter = Filter(
                width: Int32(octave.width), height: Int32(octave.height), radius: Int32(radius), vertical: vertical ? 1 : 0)
            encoder.setBytes(&filter, length: MemoryLayout<Filter>.stride, index: 0)
            encoder.setBuffer(
                vertical ? workspace.pyramid : workspace.temporary, offset: vertical ? octave.gaussian(from) * 4 : 0, index: 1)
            encoder.setBuffer(
                vertical ? workspace.temporary : workspace.pyramid, offset: vertical ? 0 : octave.gaussian(to) * 4, index: 2)
            dispatch(encoder, octave.width, octave.height)
        }
    }

    // MARK: Refinement

    private struct Refined {
        /// Octave and level in one index, from the finest.
        let level: Int
        /// Size of an octave pixel in image pixels.
        let octaveScale: Float
        var inOctave: OctaveKeypoint
    }

    /// The extrema that pass VLFeat's refinement, in its order: by level, then row, then column.
    private func refinedExtrema(in workspace: Workspace) throws -> [Refined] {
        let count = Int(workspace.extremaCount.contents().load(as: UInt32.self))
        guard count <= workspace.extremaCapacity else { throw SIFTExtractorError.tooManyExtrema(count) }
        let extrema = UnsafeBufferPointer(
            start: workspace.extrema.contents().bindMemory(to: Extremum.self, capacity: count), count: count
        ).sorted { ($0.level, $0.y, $0.x) < ($1.level, $1.y, $1.x) }
        let pyramid = UnsafePointer(workspace.pyramid.contents().bindMemory(to: Float.self, capacity: 1))
        return extrema.compactMap { extremum in
            let (index, level) = Int(extremum.level).quotientAndRemainder(dividingBy: Self.levels)
            let octave = workspace.octaves[index]
            guard let refined = Self.refine(
                pyramid + octave.gaussian(level), width: octave.width, height: octave.height,
                x: Int(extremum.x), y: Int(extremum.y), level: level)
            else { return nil }
            return Refined(
                level: Int(extremum.level), octaveScale: Float(sign: .plus, exponent: index - 1, significand: 1),
                inOctave: OctaveKeypoint(
                    x: Float(refined.x), y: Float(refined.y), sigma: Float(refined.sigma), angle: 0,
                    offset: UInt32(octave.gaussian(level + 1)), width: Int32(octave.width), height: Int32(octave.height)))
        }
    }

    /// The refinement of `vl_sift_detect`: up to five Newton steps on the difference of Gaussians
    /// around an extremum, then the peak, edge and range tests. `gaussians` points at the first of
    /// the four Gaussians around `level`.
    private static func refine(
        _ gaussians: UnsafePointer<Float>, width: Int, height: Int, x: Int, y: Int, level: Int
    ) -> (x: Double, y: Double, sigma: Double)? {
        let size = width * height
        var (x, y) = (x, y), dx = 0, dy = 0
        var b = SIMD3<Double>.zero, gradient = SIMD3<Double>.zero
        var centre = 0.0, dxx = 0.0, dyy = 0.0, dxy = 0.0
        for _ in 0..<5 {
            x += dx  // Here, not after the solve: the fifth step does not move the point.
            y += dy
            let p = gaussians + y * width + x
            func at(_ dx: Int, _ dy: Int, _ ds: Int) -> Float {
                let q = p + dy * width + dx + (ds + 1) * size
                return q[size] - q[0]
            }
            let middle = at(0, 0, 0)
            centre = Double(middle)
            gradient = 0.5 * SIMD3(
                Double(at(1, 0, 0) - at(-1, 0, 0)), Double(at(0, 1, 0) - at(0, -1, 0)), Double(at(0, 0, 1) - at(0, 0, -1)))
            dxx = Double(at(1, 0, 0) + at(-1, 0, 0)) - 2 * centre
            dyy = Double(at(0, 1, 0) + at(0, -1, 0)) - 2 * centre
            let dss = Double(at(0, 0, 1) + at(0, 0, -1)) - 2 * centre
            dxy = 0.25 * Double(at(1, 1, 0) + at(-1, -1, 0) - at(-1, 1, 0) - at(1, -1, 0))
            let dxs = 0.25 * Double(at(1, 0, 1) + at(-1, 0, -1) - at(-1, 0, 1) - at(1, 0, -1))
            let dys = 0.25 * Double(at(0, 1, 1) + at(0, -1, -1) - at(0, -1, 1) - at(0, 1, -1))
            b = solve([SIMD3(dxx, dxy, dxs), SIMD3(dxy, dyy, dys), SIMD3(dxs, dys, dss)], -gradient)

            dx = (b.x > 0.6 && x < width - 2 ? 1 : 0) + (b.x < -0.6 && x > 1 ? -1 : 0)
            dy = (b.y > 0.6 && y < height - 2 ? 1 : 0) + (b.y < -0.6 && y > 1 ? -1 : 0)
            if dx == 0 && dy == 0 { break }
        }
        let value = centre + 0.5 * (gradient * b).sum()
        let edge = (dxx + dyy) * (dxx + dyy) / (dxx * dyy - dxy * dxy)
        let refined = SIMD3(Double(x), Double(y), Double(level)) + b
        guard abs(value) > peakThreshold,
              edge >= 0, edge < (edgeThreshold + 1) * (edgeThreshold + 1) / edgeThreshold,
              abs(b.x) < 1.5, abs(b.y) < 1.5, abs(b.z) < 1.5,
              refined.x >= 0, refined.x <= Double(width - 1), refined.y >= 0, refined.y <= Double(height - 1),
              refined.z >= -1, refined.z <= Double(levels + 1)
        else { return nil }
        return (refined.x, refined.y, baseSigma * pow(2, refined.z / Double(levels)))
    }

    /// Gauss elimination with partial pivoting; zero for a singular matrix, as in VLFeat.
    private static func solve(_ matrix: [SIMD3<Double>], _ right: SIMD3<Double>) -> SIMD3<Double> {
        var rows = matrix, b = right
        for j in 0..<3 {
            var pivot = j
            for i in j..<3 where abs(rows[i][j]) > abs(rows[pivot][j]) { pivot = i }
            let value = rows[pivot][j]
            guard abs(value) >= 1e-10 else { return .zero }
            rows.swapAt(j, pivot)
            (b[j], b[pivot]) = (b[pivot], b[j])
            rows[j] /= value
            b[j] /= value
            for i in (j + 1)..<3 {
                b[i] -= rows[i][j] * b[j]
                rows[i] -= rows[i][j] * rows[j]
            }
        }
        for i in [2, 1] {
            for k in 0..<i { b[k] -= b[i] * rows[k][i] }
        }
        return b
    }

    /// COLMAP's cap: counting from the coarsest level, the level that passes `maxFeatures` is the
    /// last one kept.
    private func kept(_ keypoints: [Refined]) -> [Refined] {
        guard keypoints.count > maxFeatures else { return keypoints }
        let finest = keypoints[keypoints.count - 1 - maxFeatures].level
        return Array(keypoints[keypoints.firstIndex { $0.level >= finest }!...])
    }

    // MARK: Orientations and descriptors

    /// Runs a per-keypoint kernel that writes `outputs` values of `Output` for each keypoint.
    private func run<Output>(
        _ pipeline: any MTLComputePipelineState, _ keypoints: [OctaveKeypoint], in workspace: Workspace, outputs: Int
    ) async throws -> [Output] {
        let count = keypoints.count * outputs
        guard let input = device.makeBuffer(
                bytes: keypoints, length: keypoints.count * MemoryLayout<OctaveKeypoint>.stride, options: .storageModeShared),
              let output = device.makeBuffer(length: count * MemoryLayout<Output>.stride, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw SIFTExtractorError.allocationFailed }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(workspace.pyramid, offset: 0, index: 0)
        encoder.setBuffer(input, offset: 0, index: 1)
        encoder.setBuffer(output, offset: 0, index: 2)
        encoder.dispatchThreads(
            MTLSize(width: keypoints.count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        try await finish(commands, encoder)
        return Array(UnsafeBufferPointer(start: output.contents().bindMemory(to: Output.self, capacity: count), count: count))
    }

    private func dispatch(_ encoder: any MTLComputeCommandEncoder, _ width: Int, _ height: Int) {
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
    }

    private func finish(_ commands: any MTLCommandBuffer, _ encoder: any MTLComputeCommandEncoder) async throws {
        encoder.endEncoding()
        commands.commit()
        await commands.completed()
        if let error = commands.error { throw SIFTExtractorError.commandFailed(error.localizedDescription) }
    }
}

extension SIFTExtractor.Image {
    init(width: Int, height: Int, grey: [UInt8]) {
        self.init(width: width, height: height, pixels: grey.flatMap { [$0, $0, $0, 255] })
    }

    /// Decodes a JPEG with libjpeg-turbo, as COLMAP does: ImageIO's pixels differ enough to move 6% of
    /// the keypoints. Values are taken as stored, without color conversion.
    init(contentsOf url: URL) throws {
        let unreadable = ImagingError.unreadableImage(path: url.path(percentEncoded: false))
        guard let data = try? Data(contentsOf: url),
              let decoder = tj3InitVersion(Int32(TJINIT_DECOMPRESS.rawValue), TURBOJPEG_VERSION_NUMBER)
        else { throw unreadable }
        defer { tj3Destroy(decoder) }
        self = try data.withUnsafeBytes { bytes in
            let jpeg = bytes.bindMemory(to: UInt8.self)
            guard tj3DecompressHeader(decoder, jpeg.baseAddress, jpeg.count) == 0 else { throw unreadable }
            let width = Int(tj3Get(decoder, Int32(TJPARAM_JPEGWIDTH.rawValue)))
            let height = Int(tj3Get(decoder, Int32(TJPARAM_JPEGHEIGHT.rawValue)))
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            // Fails on warnings too, such as a truncated file.
            guard tj3Decompress8(decoder, jpeg.baseAddress, jpeg.count, &pixels, 0, Int32(TJPF_RGBX.rawValue)) == 0 else {
                throw unreadable
            }
            return .init(width: width, height: height, pixels: pixels)
        }
    }
}
