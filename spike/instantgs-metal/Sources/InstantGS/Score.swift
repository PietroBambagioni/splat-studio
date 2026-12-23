import Foundation
import simd

/// The scores of a render against its photo, as in the evaluation of 3DGS: PSNR over all the values, and SSIM with a Gaussian
/// window of 11x11 pixels and sigma 1.5, black outside the image.
public struct Score: Sendable {
    public var psnr, ssim: Double

    public init(_ render: Photo, _ photo: Photo) {
        precondition(render.width == photo.width && render.height == photo.height)
        let width = photo.width, height = photo.height, taps = StructureTensor.weights(size: 11, sigma: 1.5)
        @Sendable func color(_ image: Photo, _ i: Int) -> SIMD4<Float> { var v = SIMD4<Float>(image.pixels[i]) / 255; v.w = 0; return v }
        // In strips, each with the rows around it that its windows reach.
        let strips: [(error: Double, ssim: Double)] = collected(height, grain: 64) { rows, results in
            let first = max(0, rows.lowerBound - 5), last = min(height, rows.upperBound + 5)
            // For each pixel, along its row: the means of x, y, xx, yy, xy.
            var across = [SIMD4<Float>](repeating: .zero, count: 5 * width * (last - first)), error = 0.0, ssim = 0.0
            for y in first..<last {
                for x in 0..<width {
                    var a = SIMD4<Float>(), b = a, aa = a, bb = a, ab = a
                    for k in max(-5, -x)...min(5, width - 1 - x) {
                        let i = y * width + x + k, w = taps[k + 5], p = color(render, i), q = color(photo, i)
                        a += w * p; b += w * q; aa += w * p * p; bb += w * q * q; ab += w * p * q
                    }
                    let at = 5 * ((y - first) * width + x)
                    (across[at], across[at + 1], across[at + 2], across[at + 3], across[at + 4]) = (a, b, aa, bb, ab)
                }
            }
            for y in rows { for x in 0..<width {
                var a = SIMD4<Float>(), b = a, aa = a, bb = a, ab = a
                for k in max(-5, -y)...min(5, height - 1 - y) {
                    let at = 5 * ((y + k - first) * width + x), w = taps[k + 5]
                    a += w * across[at]; b += w * across[at + 1]; aa += w * across[at + 2]; bb += w * across[at + 3]; ab += w * across[at + 4]
                }
                let above = (2 * a * b + 1e-4) * (2 * (ab - a * b) + 9e-4), below = (a * a + b * b + 1e-4) * (aa - a * a + bb - b * b + 9e-4), s = above / below
                ssim += Double(s.x + s.y + s.z)
                let d = color(render, y * width + x) - color(photo, y * width + x)
                error += Double(simd_length_squared(d))
            } }
            results.append((error, ssim))
        }
        let values = Double(3 * width * height)
        psnr = -10 * log10(strips.reduce(0) { $0 + $1.error } / values)
        ssim = strips.reduce(0) { $0 + $1.ssim } / values
    }
}
