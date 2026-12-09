import Accelerate
import CoreGraphics
import CoreVideo
import Dispatch

/// Static display-light conversion of HLG video to SDR, after Recommendation ITU-R BT.2100 and
/// Report ITU-R BT.2408-9:
///
/// 1. HLG inverse OETF and OOTF for a 1000 cd/m² display (system gamma 1.2), with the display
///    light expressed relative to HDR reference white (203 cd/m², 75% HLG).
/// 2. BT.2020 to BT.709 primaries in linear light (BT.2087), negative values clipped.
/// 3. OOTF "gamma" adjustment of 1/1.15 on luminance: the inverse of the adjustment BT.2408
///    § 5.1.3.2 applies when mapping SDR into HDR, which preserves shadows and midtones on a
///    100 cd/m² display.
/// 4. HDR reference white to 90% SDR (75%HLG-90%SDR, BT.2408 Annex 8). Above it an exponential
///    shoulder with continuous slope compresses the highlights into the remaining range. The curve
///    is applied as a gain on luminance, so hue and saturation are kept until a channel clips.
/// 5. BT.1886 encoding (gamma 2.4).
///
/// AVFoundation's own HLG to SDR conversion puts reference white at about 60% SDR, with midtones
/// 1-1.5 stops darker; on a dim indoor clip that cost SIFT about a quarter of its keypoints.
/// The conversion is static, so the same scene radiance maps to the same value in every frame,
/// which SfM and training need. Dolby Vision metadata (per frame) is deliberately not applied.
enum HLGToSDR {
    static let peakLuminance: Float = 1000
    static let referenceWhiteLuminance: Float = 203
    static let systemGamma: Float = 1.2
    static let ootfAdjustment: Float = 1.15
    static let referenceWhiteSignal: Float = 0.9
    static let sdrGamma: Float = 2.4

    private static let (a, b, c): (Float, Float, Float) = (0.17883277, 0.28466892, 0.55991073)
    private static let bt2020Luma: (Float, Float, Float) = (0.2627, 0.6780, 0.0593)
    private static let bt709Luma: (Float, Float, Float) = (0.2126, 0.7152, 0.0722)
    private static let bt2020ToBT709: [(Float, Float, Float)] = [
        (1.6605, -0.5876, -0.0728),
        (-0.1246, 1.1329, -0.0083),
        (-0.0182, -0.1006, 1.1187),
    ]

    /// Downscales an RGBA half-float pixel buffer holding the HLG signal (BT.2020 R'G'B') to fit
    /// `maxDimension`, then converts it to an 8-bit SDR image tagged sRGB like the other frames.
    static func image(from pixelBuffer: CVPixelBuffer, maxDimension: Int) throws -> CGImage {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_64RGBAHalf else { throw ImagingError.unsupportedPixelFormat(format) }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        var source = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            height: vImagePixelCount(CVPixelBufferGetHeight(pixelBuffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(pixelBuffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        let (width, height) = Imaging.fitted(width: Int(source.width), height: Int(source.height), maxDimension: maxDimension)
        var scaled = try vImage_Buffer(width: width, height: height, bitsPerPixel: 64)
        defer { scaled.free() }
        // Scaled in the HLG signal domain, as ffmpeg's scaler does in the reference script.
        try Imaging.check(vImageScale_ARGB16F(&source, &scaled, nil, vImage_Flags(kvImageHighQualityResampling)))

        // Half-float RGBA to float RGBA (as one plane of 4 × width samples), then to planes.
        let count = width * height
        var rgba = [Float](repeating: 0, count: 4 * count)
        var red = [Float](repeating: 0, count: count)
        var green = red, blue = red, alpha = red
        try rgba.withUnsafeMutableBytes { rgbaBytes in
            var halfSamples = vImage_Buffer(
                data: scaled.data, height: vImagePixelCount(height), width: vImagePixelCount(4 * width),
                rowBytes: scaled.rowBytes)
            var floatSamples = planar(rgbaBytes, width: 4 * width, height: height)
            try Imaging.check(vImageConvert_Planar16FtoPlanarF(&halfSamples, &floatSamples, vImage_Flags(kvImageNoFlags)))
            var interleaved = planar(rgbaBytes, width: width, height: height, bytesPerPixel: 16)
            try withPlanes(&red, &green, &blue, &alpha, width: width, height: height) { r, g, b, a in
                // Memory order is R, G, B, A; the routine names it A, R, G, B.
                try Imaging.check(vImageConvert_ARGBFFFFtoPlanarF(&interleaved, &r, &g, &b, &a, vImage_Flags(kvImageNoFlags)))
            }
        }

        convertInChunks(red: &red, green: &green, blue: &blue)

        var output = try vImage_Buffer(width: width, height: height, bitsPerPixel: 32)
        defer { output.free() }
        try withPlanes(&red, &green, &blue, &alpha, width: width, height: height) { r, g, b, a in
            // Written as R, G, B, X: the fourth byte is ignored by the image format below.
            try Imaging.check(vImageConvert_PlanarFToARGB8888(
                &r, &g, &b, &a, &output, [1, 1, 1, 1], [0, 0, 0, 0], vImage_Flags(kvImageNoFlags)))
        }
        guard let imageFormat = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
        else { throw ImagingError.vImage(kvImageInvalidImageFormat) }
        return try output.createCGImage(format: imageFormat)
    }

    /// Converts HLG signal planes (BT.2020 R'G'B', nominally 0-1) in place to BT.1886-encoded
    /// BT.709 SDR planes in 0-1.
    static func convert(red: inout [Float], green: inout [Float], blue: inout [Float]) {
        // 1. Scene light, OOTF gain to display light relative to reference white.
        let scene = [sceneLight(red), sceneLight(green), sceneLight(blue)]
        let ootfGain = vDSP.multiply(
            peakLuminance / referenceWhiteLuminance,
            power(weightedSum(scene, bt2020Luma), systemGamma - 1))
        // 2. BT.709 primaries, out-of-gamut values clipped.
        let display = bt2020ToBT709.map { row in
            vDSP.threshold(vDSP.multiply(ootfGain, weightedSum(scene, row)), to: 0, with: .clampToThreshold)
        }
        // 3-4. Tone curve on luminance, applied as a gain.
        let luminance = weightedSum(display, bt709Luma)
        let adjusted = power(luminance, 1 / ootfAdjustment)
        let white = Foundation.pow(referenceWhiteSignal, sdrGamma)
        let slope = white / (1 - white)
        let linear = vDSP.multiply(white, adjusted)
        // 1 - (1 - white) · exp(-(x - 1) · white / (1 - white)): value and slope match at x = 1.
        let shoulder = vDSP.add(1, vDSP.multiply(white - 1, vForce.exp(vDSP.add(slope, vDSP.multiply(-slope, adjusted)))))
        let mapped = select(where: adjusted, atLeast: 1, then: shoulder, else: linear)
        let gain = vDSP.divide(mapped, vDSP.threshold(luminance, to: .leastNormalMagnitude, with: .clampToThreshold))
        // 5. BT.1886 encoding.
        let encoded = display.map { power(vDSP.clip(vDSP.multiply(gain, $0), to: 0...1), 1 / sdrGamma) }
        (red, green, blue) = (encoded[0], encoded[1], encoded[2])
    }

    /// `convert` over cache-sized chunks, in parallel. On whole 2-megapixel planes the time goes
    /// into allocating and faulting in the temporaries (74 ms a frame against 6 ms in chunks).
    private static func convertInChunks(red: inout [Float], green: inout [Float], blue: inout [Float]) {
        let count = red.count
        let chunk = 16_384
        red.withUnsafeMutableBufferPointer { r in
            green.withUnsafeMutableBufferPointer { g in
                blue.withUnsafeMutableBufferPointer { b in
                    // Safe to share: each iteration reads and writes its own range only.
                    nonisolated(unsafe) let planes = (r, g, b)
                    DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { index in
                        let range = index * chunk ..< min(count, (index + 1) * chunk)
                        var (cr, cg, cb) = (Array(planes.0[range]), Array(planes.1[range]), Array(planes.2[range]))
                        convert(red: &cr, green: &cg, blue: &cb)
                        _ = UnsafeMutableBufferPointer(rebasing: planes.0[range]).update(fromContentsOf: cr)
                        _ = UnsafeMutableBufferPointer(rebasing: planes.1[range]).update(fromContentsOf: cg)
                        _ = UnsafeMutableBufferPointer(rebasing: planes.2[range]).update(fromContentsOf: cb)
                    }
                }
            }
        }
    }

    /// HLG inverse OETF (BT.2100): signal to normalized scene light, 0-1.
    private static func sceneLight(_ signal: [Float]) -> [Float] {
        let x = vDSP.clip(signal, to: 0...1)
        let low = vDSP.multiply(1 / 3, vDSP.square(x))
        let high = vDSP.multiply(1 / 12, vDSP.add(b, vForce.exp(vDSP.add(-c / a, vDSP.multiply(1 / a, x)))))
        return select(where: x, atLeast: 0.5, then: high, else: low)
    }

    /// `then[i]` where `x[i] >= threshold`, else `otherwise[i]`, without branching per element.
    private static func select(where x: [Float], atLeast threshold: Float, then: [Float], else otherwise: [Float]) -> [Float] {
        let mask = vDSP.add(0.5, vDSP.threshold(x, to: threshold, with: .signedConstant(0.5)))
        return vDSP.add(otherwise, vDSP.multiply(mask, vDSP.subtract(then, otherwise)))
    }

    private static func weightedSum(_ planes: [[Float]], _ weights: (Float, Float, Float)) -> [Float] {
        vDSP.add(
            vDSP.multiply(weights.0, planes[0]),
            vDSP.add(vDSP.multiply(weights.1, planes[1]), vDSP.multiply(weights.2, planes[2])))
    }

    private static func power(_ x: [Float], _ exponent: Float) -> [Float] {
        var result = [Float](repeating: 0, count: x.count)
        var exponent = exponent
        var count = Int32(x.count)
        vvpowsf(&result, &exponent, x, &count)
        return result
    }

    private static func planar(
        _ bytes: UnsafeMutableRawBufferPointer, width: Int, height: Int, bytesPerPixel: Int = 4
    ) -> vImage_Buffer {
        vImage_Buffer(
            data: bytes.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width),
            rowBytes: width * bytesPerPixel)
    }

    private static func withPlanes(
        _ p0: inout [Float], _ p1: inout [Float], _ p2: inout [Float], _ p3: inout [Float], width: Int, height: Int,
        _ body: (inout vImage_Buffer, inout vImage_Buffer, inout vImage_Buffer, inout vImage_Buffer) throws -> Void
    ) throws {
        try p0.withUnsafeMutableBytes { b0 in
            try p1.withUnsafeMutableBytes { b1 in
                try p2.withUnsafeMutableBytes { b2 in
                    try p3.withUnsafeMutableBytes { b3 in
                        var v0 = planar(b0, width: width, height: height)
                        var v1 = planar(b1, width: width, height: height)
                        var v2 = planar(b2, width: width, height: height)
                        var v3 = planar(b3, width: width, height: height)
                        try body(&v0, &v1, &v2, &v3)
                    }
                }
            }
        }
    }
}
