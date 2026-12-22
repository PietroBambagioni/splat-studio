import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImagingError: Error, Equatable, LocalizedError {
    case unreadableImage(path: String)
    case unsupportedPixelFormat(OSType)
    case vImage(Int)
    case writeFailed(path: String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage(let path): return "Cannot read the image \(path)."
        case .unsupportedPixelFormat(let format):
            // Pixel formats are four-character codes, such as 'BGRA'.
            let code = String(decoding: withUnsafeBytes(of: format.bigEndian) { Array($0) }, as: UTF8.self)
            return "Unsupported pixel format '\(code)'."
        case .vImage(let code): return "Image processing failed with vImage error \(code)."
        case .writeFailed(let path): return "Cannot write \(path)."
        }
    }
}

/// Image conversions shared by the frame and blur steps.
enum Imaging {
    static let jpegQuality = 0.95

    /// Copies a BGRA pixel buffer into a CGImage whose longest side is at most `maxDimension`,
    /// downscaling with Lanczos (vImage high-quality resampling). Pixel values are kept as
    /// decoded and tagged sRGB, the convention of ffmpeg-based pipelines: Rec.709 and sRGB share
    /// primaries, and SfM and training treat frames as sRGB.
    static func image(from pixelBuffer: CVPixelBuffer, maxDimension: Int) throws -> CGImage {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_32BGRA else { throw ImagingError.unsupportedPixelFormat(format) }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        var source = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            height: vImagePixelCount(CVPixelBufferGetHeight(pixelBuffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(pixelBuffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        let (width, height) = fitted(width: Int(source.width), height: Int(source.height), maxDimension: maxDimension)
        var scaled = try vImage_Buffer(width: width, height: height, bitsPerPixel: 32)
        defer { scaled.free() }
        // Scaling is channel-order agnostic, so the BGRA buffer goes through the ARGB routine.
        try check(vImageScale_ARGB8888(&source, &scaled, nil, vImage_Flags(kvImageHighQualityResampling)))

        guard let format = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.noneSkipFirst.rawValue))
        else { throw ImagingError.vImage(kvImageInvalidImageFormat) }
        return try scaled.createCGImage(format: format)
    }

    /// Loads a photo with its EXIF orientation applied, longest side at most `maxDimension`,
    /// converted to sRGB (iPhone photos are Display P3). HDR gain maps are ignored.
    static func photo(at url: URL, maxDimension: Int) throws -> CGImage {
        let image = try thumbnail(of: url, maxPixelSize: maxDimension)
        return try redraw(image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, alpha: .noneSkipLast)
    }

    /// The EXIF fields COLMAP groups photos into cameras by and takes its focal length prior from
    /// (make, model, focal length). Nothing else is kept: photos carry GPS coordinates and times.
    static func cameraProperties(of url: URL) throws -> [CFString: Any] {
        let properties = try self.properties(of: url)
        var result: [CFString: Any] = [:]
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let kept = tiff.filter { [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel].contains($0.key) }
            if !kept.isEmpty { result[kCGImagePropertyTIFFDictionary] = kept }
        }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            let keys = [kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm]
            let kept = exif.filter { keys.contains($0.key) }
            if !kept.isEmpty { result[kCGImagePropertyExifDictionary] = kept }
        }
        return result
    }

    /// Writes `image` as a JPEG with only the given metadata (for example `cameraProperties`).
    static func writeJPEG(_ image: CGImage, to url: URL, properties: [CFString: Any] = [:]) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ImagingError.writeFailed(path: url.path(percentEncoded: false)) }
        let options = properties.merging([kCGImageDestinationLossyCompressionQuality: jpegQuality]) { $1 }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImagingError.writeFailed(path: url.path(percentEncoded: false))
        }
    }

    /// The image's ImageIO properties (size, TIFF, EXIF, GPS dictionaries).
    static func properties(of url: URL) throws -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { throw ImagingError.unreadableImage(path: url.path(percentEncoded: false)) }
        return properties
    }

    static func pixelSize(of url: URL) throws -> (width: Int, height: Int) {
        guard let properties = try? self.properties(of: url),
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw ImagingError.unreadableImage(path: url.path(percentEncoded: false)) }
        return (width, height)
    }

    /// Sharpness as the variance of the Laplacian of the grayscale image (0-255 scale), computed
    /// at most `targetWidth` wide (never upscaled), so frame scores do not depend on `maxDimension`.
    static func laplacianVariance(of url: URL, width targetWidth: Int) throws -> Double {
        let (width, height) = try pixelSize(of: url)
        let maxPixelSize = Int((Double(targetWidth) * Double(max(width, height)) / Double(width)).rounded())
        let gray = try redraw(
            try thumbnail(of: url, maxPixelSize: maxPixelSize), colorSpace: CGColorSpaceCreateDeviceGray(), alpha: .none)
        guard let data = gray.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            throw ImagingError.unreadableImage(path: url.path(percentEncoded: false))
        }

        var planar8 = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: bytes), height: vImagePixelCount(gray.height),
            width: vImagePixelCount(gray.width), rowBytes: gray.bytesPerRow)
        var input = try vImage_Buffer(width: gray.width, height: gray.height, bitsPerPixel: 32)
        defer { input.free() }
        var laplacian = try vImage_Buffer(width: gray.width, height: gray.height, bitsPerPixel: 32)
        defer { laplacian.free() }
        try check(vImageConvert_Planar8toPlanarF(&planar8, &input, 255, 0, vImage_Flags(kvImageNoFlags)))
        let kernel: [Float] = [0, 1, 0, 1, -4, 1, 0, 1, 0]
        try check(vImageConvolve_PlanarF(
            &input, &laplacian, nil, 0, 0, kernel, 3, 3, 0, vImage_Flags(kvImageEdgeExtend)))

        // Rows may be padded, so accumulate row by row.
        var sum = 0.0
        var sumOfSquares = 0.0
        for row in 0..<gray.height {
            let pointer = (laplacian.data + row * laplacian.rowBytes).assumingMemoryBound(to: Float.self)
            let values = UnsafeBufferPointer(start: pointer, count: gray.width)
            sum += Double(vDSP.sum(values))
            sumOfSquares += Double(vDSP.sumOfSquares(values))
        }
        let count = Double(gray.width * gray.height)
        let mean = sum / count
        return sumOfSquares / count - mean * mean
    }

    private static func thumbnail(of url: URL, maxPixelSize: Int) throws -> CGImage {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { throw ImagingError.unreadableImage(path: url.path(percentEncoded: false)) }
        return image
    }

    /// Draws `image` into an 8-bit bitmap in `colorSpace` (a color-managed conversion).
    private static func redraw(_ image: CGImage, colorSpace: CGColorSpace, alpha: CGImageAlphaInfo) throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: alpha.rawValue)
        else { throw ImagingError.vImage(kvImageInvalidImageFormat) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw ImagingError.vImage(kvImageInternalError) }
        return result
    }

    /// Size that fits within `maxDimension` on the longest side, never upscaled.
    static func fitted(width: Int, height: Int, maxDimension: Int) -> (width: Int, height: Int) {
        let scale = min(1, Double(maxDimension) / Double(max(width, height)))
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    static func check(_ error: vImage_Error) throws {
        guard error == kvImageNoError else { throw ImagingError.vImage(error) }
    }
}
