import CoreGraphics
import Foundation
import ImageIO
import simd

public struct Camera: Sendable {
    public var name: String
    public var width, height: Int
    /// In pixels of the full image; the corner of the first pixel is at zero.
    public var fx, fy, cx, cy: Float
    /// World to camera.
    public var rotation: simd_float3x3
    public var translation: SIMD3<Float>
    public var centre: SIMD3<Float> { -(rotation.transpose * translation) }

    /// The same camera for a photo of another size: the datasets of 3DGS have photos smaller than their cameras say.
    func resized(_ width: Int, _ height: Int) -> Camera {
        let x = Float(width) / Float(self.width), y = Float(height) / Float(self.height)
        var camera = self
        (camera.width, camera.height, camera.fx, camera.fy, camera.cx, camera.cy) = (width, height, fx * x, fy * y, cx * x, cy * y)
        return camera
    }
}

/// Four bytes a pixel, the last one not used.
public struct Photo: Sendable {
    public var width, height: Int
    public var pixels: [SIMD4<UInt8>]
}

public struct Dataset: Sendable {
    public var training: [Camera], test: [Camera]
    public var points: [SIMD3<Float>], colors: [SIMD3<Float>]
    public var images: URL
    /// Radius of the training cameras around their mean, plus a tenth: the unit of the learning rate of the positions.
    public var extent: Float

    /// A COLMAP dataset with `images/` and `sparse/0`. Every `testEvery`th image in the order of the names is held out; 0 holds out none.
    public init(_ folder: URL, testEvery: Int = 8) throws {
        let sparse = folder.appending(path: "sparse/0")
        let intrinsics = try Self.intrinsics(sparse.appending(path: "cameras.bin"))
        images = folder.appending(path: "images")
        let photos = images
        let cameras = try Self.cameras(sparse.appending(path: "images.bin"), intrinsics).sorted { $0.name < $1.name }.map { camera in
            let url = photos.appending(path: camera.name)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { throw DatasetError.invalid("cannot read \(url.path)") }
            return camera.resized(width, height)
        }
        guard cameras.count > 1 else { throw DatasetError.invalid("\(sparse.path) has \(cameras.count) images") }
        training = cameras.enumerated().filter { testEvery == 0 || $0.offset % testEvery != 0 }.map(\.element)
        test = cameras.enumerated().filter { testEvery != 0 && $0.offset % testEvery == 0 }.map(\.element)
        (points, colors) = try Self.points(sparse.appending(path: "points3D.bin"))
        extent = Self.extent(training.map(\.centre))
    }

    /// The size of the scene as in 3DGS, 1.1 times the largest distance of a camera from their mean, but without the cameras that the
    /// SfM has put far from all others: three of them made IMG_2006 ten times larger, and its splats ten times too fast.
    static func extent(_ centres: [SIMD3<Float>]) -> Float {
        func median(_ values: [Float]) -> Float { values.sorted()[values.count / 2] }
        let middle = SIMD3(median(centres.map(\.x)), median(centres.map(\.y)), median(centres.map(\.z)))
        let distances = centres.map { simd_distance($0, middle) }, limit = 5 * median(distances)
        let near = zip(centres, distances).filter { $1 <= limit }.map(\.0), mean = near.reduce(SIMD3<Float>(), +) / Float(near.count)
        return 1.1 * near.map { simd_distance($0, mean) }.max()!
    }

    public enum DatasetError: Error { case invalid(String) }

    private struct Reader {
        let data: Data, name: String
        var offset = 0
        init(_ url: URL) throws { data = try Data(contentsOf: url, options: .mappedIfSafe); name = url.path }
        mutating func read<T>(_: T.Type) throws -> T {
            guard offset + MemoryLayout<T>.size <= data.count else { throw DatasetError.invalid("\(name) ends early") }
            defer { offset += MemoryLayout<T>.size }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        }
        mutating func skip(_ bytes: UInt64) throws {
            guard bytes <= UInt64(data.count - offset) else { throw DatasetError.invalid("\(name) ends early") }
            offset += Int(bytes)
        }
        mutating func text() throws -> String {
            var bytes: [UInt8] = []
            while case let byte = try read(UInt8.self), byte != 0 { bytes.append(byte) }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func intrinsics(_ url: URL) throws -> [UInt32: Camera] {
        var reader = try Reader(url), result: [UInt32: Camera] = [:]
        for _ in 0..<(try reader.read(UInt64.self)) {
            let id = try reader.read(UInt32.self), model = try reader.read(Int32.self)
            let width = Int(try reader.read(UInt64.self)), height = Int(try reader.read(UInt64.self))
            guard model == 0 || model == 1 else { throw DatasetError.invalid("camera \(id) has model \(model): only SIMPLE_PINHOLE and PINHOLE") }
            let values = try (0..<(model == 0 ? 3 : 4)).map { _ in Float(try reader.read(Double.self)) }
            result[id] = Camera(
                name: "", width: width, height: height, fx: values[0], fy: model == 0 ? values[0] : values[1],
                cx: values[values.count - 2], cy: values[values.count - 1], rotation: .init(1), translation: .zero)
        }
        return result
    }

    private static func cameras(_ url: URL, _ intrinsics: [UInt32: Camera]) throws -> [Camera] {
        var reader = try Reader(url), result: [Camera] = []
        for _ in 0..<(try reader.read(UInt64.self)) {
            _ = try reader.read(UInt32.self)
            let q = try (0..<4).map { _ in try reader.read(Double.self) }, t = try (0..<3).map { _ in Float(try reader.read(Double.self)) }
            let id = try reader.read(UInt32.self)
            guard var camera = intrinsics[id] else { throw DatasetError.invalid("camera \(id) is missing") }
            camera.name = try reader.text()
            camera.rotation = simd_float3x3(simd_quatf(ix: Float(q[1]), iy: Float(q[2]), iz: Float(q[3]), r: Float(q[0])).normalized)
            camera.translation = SIMD3(t[0], t[1], t[2])
            try reader.skip(24 * min(try reader.read(UInt64.self), 1 << 40))
            result.append(camera)
        }
        return result
    }

    private static func points(_ url: URL) throws -> ([SIMD3<Float>], [SIMD3<Float>]) {
        var reader = try Reader(url), points: [SIMD3<Float>] = [], colors: [SIMD3<Float>] = []
        for _ in 0..<(try reader.read(UInt64.self)) {
            _ = try reader.read(UInt64.self)
            let p = try (0..<3).map { _ in Float(try reader.read(Double.self)) }, c = try (0..<3).map { _ in Float(try reader.read(UInt8.self)) / 255 }
            _ = try reader.read(Double.self)
            points.append(SIMD3(p[0], p[1], p[2]))
            colors.append(SIMD3(c[0], c[1], c[2]))
            try reader.skip(8 * min(try reader.read(UInt64.self), 1 << 40))
        }
        return (points, colors)
    }

    public func photo(_ camera: Camera) throws -> Photo {
        let url = images.appending(path: camera.name)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DatasetError.invalid("cannot read \(url.path)")
        }
        guard image.width == camera.width, image.height == camera.height else {
            throw DatasetError.invalid("\(camera.name) is \(image.width)x\(image.height), its camera \(camera.width)x\(camera.height)")
        }
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: image.width * image.height)
        try pixels.withUnsafeMutableBytes { bytes in
            // In the color space of the file, so that the values are those stored in it.
            guard let context = CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 4 * image.width,
                space: image.colorSpace?.model == .rgb ? image.colorSpace! : CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw DatasetError.invalid("cannot draw \(url.path)") }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Photo(width: image.width, height: image.height, pixels: pixels)
    }
}

extension Photo {
    static func size(_ width: Int, _ height: Int, reducedBy factor: Double) -> (width: Int, height: Int) {
        (max(1, Int((Double(width) / factor).rounded(.toNearestOrEven))), max(1, Int((Double(height) / factor).rounded(.toNearestOrEven))))
    }

    /// Bilinear with the filter as wide as the reduction, as PyTorch's `antialias=True`, which InstantGS uses.
    public func reduced(by factor: Double) -> Photo {
        let (w, h) = Self.size(width, height, reducedBy: factor)
        func taps(_ from: Int, _ to: Int) -> [(first: Int, weights: [Float])] {
            let ratio = Double(from) / Double(to), support = max(ratio, 1)
            return (0..<to).map { i in
                let centre = (Double(i) + 0.5) * ratio
                let first = max(0, Int((centre - support + 0.5).rounded(.down))), last = min(from, Int((centre + support + 0.5).rounded(.down)))
                let weights = (first..<last).map { max(0, 1 - abs((Double($0) + 0.5 - centre) / support)) }, sum = weights.reduce(0, +)
                return (first, weights.map { Float($0 / sum) })
            }
        }
        let columns = taps(width, w), rows = taps(height, h)
        var narrow = [SIMD4<Float>](repeating: .zero, count: w * height)
        pixels.withUnsafeBufferPointer { source in
            for y in 0..<height { for x in 0..<w {
                var sum = SIMD4<Float>()
                for (k, weight) in columns[x].weights.enumerated() { sum += weight * SIMD4<Float>(source[y * width + columns[x].first + k]) }
                narrow[y * w + x] = sum
            } }
        }
        var result = [SIMD4<UInt8>](repeating: .zero, count: w * h)
        narrow.withUnsafeBufferPointer { source in
            for y in 0..<h { for x in 0..<w {
                var sum = SIMD4<Float>()
                for (k, weight) in rows[y].weights.enumerated() { sum += weight * source[(rows[y].first + k) * w + x] }
                result[y * w + x] = SIMD4<UInt8>(sum.clamped(lowerBound: .zero, upperBound: .init(repeating: 255)), rounding: .toNearestOrEven)
            } }
        }
        return Photo(width: w, height: h, pixels: result)
    }
}
