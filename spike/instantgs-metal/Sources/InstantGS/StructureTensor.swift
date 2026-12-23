import Foundation
import simd

/// The finest detail around each pixel of a photo, as one over its wavelength in pixels: the square root of the larger
/// eigenvalue of a structure tensor blended over four scales. InstantGS's `structure_tensor.cpp`, on the CPU.
enum StructureTensor {
    static func detail(of photo: Photo) -> [Float] {
        let image = Plane(width: photo.width, height: photo.height, values: photo.pixels.map { var v = SIMD4<Float>($0) / 255; v.w = 0; return v })
        let scales = [1.0, 1.5, 2.25, 3.375], base = weights(size: 9, sigma: 1)
        let smooth = image.blurred(base)
        var tensor = smooth.sobelProducts().blurred(base)
        let most = tensor.values.reduce(Float(0)) { max($0, $1.x + $1.z) } + 1e-6
        for i in tensor.values.indices { tensor.values[i] /= most }
        let tensors = scales.map { tensor.reduced(sigma: 3 * $0) }

        var bands = [image.distance(to: smooth)], current = smooth
        for i in 1..<scales.count {
            let sigma = (scales[i] * scales[i] - scales[i - 1] * scales[i - 1]).squareRoot()
            let next = i + 1 == scales.count
                ? current.reduced(sigma: sigma)
                : current.blurred(weights(size: size(current.width, current.height, sigma), sigma: sigma))
            bands.append(current.distance(to: next.resized(current.width, current.height)).reduced(sigma: 2 * scales[i]))
            current = next
        }

        var sum = [SIMD4<Float>](repeating: .zero, count: photo.width * photo.height)
        for i in scales.indices {
            let t = tensors[i].resized(photo.width, photo.height), band = bands[i].resized(photo.width, photo.height)
            let inverseSquare = Float(1 / (scales[i] * scales[i]))
            for p in sum.indices {
                let weight = band.values[p].x * band.values[p].x * band.values[p].x, v = t.values[p]
                var part = v * (weight * inverseSquare / (v.x + v.z + 1e-6))
                part.w = weight
                sum[p] += part
            }
        }
        return sum.map { s in
            let v = s / (s.w + 1e-6), half = (v.x + v.z) / 2
            return (half + max(half * half - (v.x * v.z - v.y * v.y), 0).squareRoot()).squareRoot()
        }
    }

    static func weights(size: Int, sigma: Double) -> [Float] {
        let radius = size / 2, values = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }, sum = values.reduce(0, +)
        return values.map { Float($0 / sum) }
    }

    static func size(_ width: Int, _ height: Int, _ sigma: Double) -> Int {
        min(Int(8 * sigma + 1) | 1, (height - 1) * 2 - 1, (width - 1) * 2 - 1)
    }

    struct Plane {
        var width, height: Int
        var values: [SIMD4<Float>]

        /// Separable, with the image mirrored at its borders.
        func blurred(_ weights: [Float]) -> Plane {
            let radius = weights.count / 2
            func mirrored(_ i: Int, _ size: Int) -> Int {
                var i = i
                while size > 1 && (i < 0 || i >= size) { i = i < 0 ? -i : 2 * size - 2 - i }
                return size > 1 ? i : 0
            }
            var across = values, result = values
            values.withUnsafeBufferPointer { source in across.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    let row = y * width
                    for x in 0..<width {
                        var sum = SIMD4<Float>()
                        if x >= radius && x + radius < width {
                            for k in weights.indices { sum += weights[k] * source[row + x + k - radius] }
                        } else {
                            for k in weights.indices { sum += weights[k] * source[row + mirrored(x + k - radius, width)] }
                        }
                        out[row + x] = sum
                    }
                }
            } }
            across.withUnsafeBufferPointer { source in result.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    for x in 0..<width { out[y * width + x] = .zero }
                    for k in weights.indices {
                        let row = mirrored(y + k - radius, height) * width, weight = weights[k]
                        for x in 0..<width { out[y * width + x] += weight * source[row + x] }
                    }
                }
            } }
            return Plane(width: width, height: height, values: result)
        }

        /// Bilinear between pixel centres, without a filter.
        func resized(_ w: Int, _ h: Int) -> Plane {
            if w == width && h == height { return self }
            func taps(_ from: Int, _ to: Int) -> [(Int, Int, Float)] {
                (0..<to).map { i in
                    let at = max(0, Float(from) / Float(to) * (Float(i) + 0.5) - 0.5), low = min(Int(at), from - 1)
                    return (low, min(low + 1, from - 1), min(max(at - Float(low), 0), 1))
                }
            }
            let columns = taps(width, w), rows = taps(height, h)
            var result = [SIMD4<Float>](repeating: .zero, count: w * h)
            values.withUnsafeBufferPointer { s in
                for y in 0..<h {
                    let (y0, y1, fy) = rows[y]
                    for x in 0..<w {
                        let (x0, x1, fx) = columns[x]
                        let top = simd_mix(s[y0 * width + x0], s[y0 * width + x1], .init(repeating: fx))
                        let bottom = simd_mix(s[y1 * width + x0], s[y1 * width + x1], .init(repeating: fx))
                        result[y * w + x] = simd_mix(top, bottom, .init(repeating: fy))
                    }
                }
            }
            return Plane(width: w, height: h, values: result)
        }

        /// Reduced by the whole part of sigma, then blurred by what is left of it.
        func reduced(sigma: Double) -> Plane {
            let scale = max(1, min(Int(sigma), height / 4, width / 4)), h = height / scale, w = width / scale
            let left = sigma / (Double(height) / Double(h))
            return resized(w, h).blurred(StructureTensor.weights(size: StructureTensor.size(w, h, left), sigma: left))
        }

        func distance(to other: Plane) -> Plane {
            var result = self
            for i in values.indices { result.values[i] = SIMD4(simd_length(values[i] - other.values[i]), 0, 0, 0) }
            return result
        }

        /// Products of the derivatives summed over the channels: xx, xy, yy.
        func sobelProducts() -> Plane {
            var result = self
            func value(_ x: Int, _ y: Int) -> SIMD4<Float> { x < 0 || y < 0 || x >= width || y >= height ? .zero : values[y * width + x] }
            for y in 0..<height { for x in 0..<width {
                let right = value(x + 1, y - 1) + 2 * value(x + 1, y) + value(x + 1, y + 1), left = value(x - 1, y - 1) + 2 * value(x - 1, y) + value(x - 1, y + 1)
                let below = value(x - 1, y + 1) + 2 * value(x, y + 1) + value(x + 1, y + 1), above = value(x - 1, y - 1) + 2 * value(x, y - 1) + value(x + 1, y - 1)
                let dx = right - left, dy = below - above
                result.values[y * width + x] = SIMD4(simd_dot(dx, dx), simd_dot(dx, dy), simd_dot(dy, dy), 0)
            } }
            return result
        }
    }
}
