import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Frame content for synthetic media: a checkerboard is sharp, a flat gray image has no edges.
enum Pattern: Sendable {
    case checkerboard
    case flat
}

/// Writes an H.264 movie of `frameCount` frames at `fps`, frame `i` showing `pattern(i)`.
func writeVideo(
    to url: URL, width: Int, height: Int, fps: Int32, frameCount: Int,
    transform: CGAffineTransform = .identity, pattern: (Int) -> Pattern = { _ in .checkerboard }
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ])
    input.transform = transform
    try await write(writer, input: input, frameCount: frameCount, timescale: fps) {
        try pixelBuffer(width: width, height: height, pattern: pattern($0))
    }
}

/// Writes a 10-bit HEVC movie tagged HLG BT.2020 whose frames are vertical gray bands with the
/// given HLG signal levels (0-1), left to right.
func writeHLGVideo(to url: URL, width: Int, height: Int, frameCount: Int, levels: [Double]) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ],
        AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String],
    ])
    try await write(writer, input: input, frameCount: frameCount, timescale: 30) { _ in
        try hlgPixelBuffer(width: width, height: height, levels: levels)
    }
}

/// Appends frame `i` at time i / `timescale` until `frameCount`, then finishes the file. Polls with
/// `appendImmediately`: the receiver's async `append` sometimes never returned while Brush trained,
/// as also reported on Apple's forums (thread 813867).
private func write(
    _ writer: AVAssetWriter, input: AVAssetWriterInput, frameCount: Int, timescale: Int32,
    frame: (Int) throws -> CVPixelBuffer
) async throws {
    let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
    try writer.start()
    writer.startSession(atSourceTime: .zero)
    for index in 0..<frameCount {
        let buffer = CVReadOnlyPixelBuffer(unsafeBuffer: try frame(index))
        let time = CMTime(value: CMTimeValue(index), timescale: timescale)
        while try !receiver.appendImmediately(buffer, with: time) {
            if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    receiver.finish()
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

/// RGBA bytes of an image file, drawn into an sRGB bitmap (no conversion for sRGB-tagged files).
func rgbaPixels(of url: URL) throws -> (width: Int, bytes: [UInt8]) {
    let source = try require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try require(CGContext(
            data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return (image.width, bytes)
}

/// Writes a JPEG with the given EXIF orientation (6: the stored image must be rotated 90° to display)
/// and any other properties (`kCGImagePropertyTIFFDictionary`, `kCGImagePropertyGPSDictionary`…).
func writePhoto(
    to url: URL, width: Int, height: Int, orientation: Int = 1, pattern: Pattern = .checkerboard,
    properties: [CFString: Any] = [:]
) throws {
    let destination = try require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
    let all = properties.merging([kCGImagePropertyOrientation: orientation]) { $1 }
    CGImageDestinationAddImage(destination, try image(width: width, height: height, pattern: pattern), all as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

func image(width: Int, height: Int, pattern: Pattern) throws -> CGImage {
    let context = try require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    draw(pattern, in: context, width: width, height: height)
    return try require(context.makeImage())
}

private func pixelBuffer(width: Int, height: Int, pattern: Pattern) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
          let buffer
    else { throw CocoaError(.fileWriteUnknown) }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let context = try require(CGContext(
        data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue))
    draw(pattern, in: context, width: width, height: height)
    return buffer
}

/// 4:2:0 10-bit video-range frame (samples in the high bits of 16-bit words) with neutral chroma.
private func hlgPixelBuffer(width: Int, height: Int, levels: [Double]) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &buffer)
        == kCVReturnSuccess, let buffer
    else { throw CocoaError(.fileWriteUnknown) }
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for plane in 0..<2 {
        let base = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
            let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width {  // luma: one sample per pixel; chroma: Cb, Cr pairs per 2 pixels
                let code = plane == 0 ? 64 + 876 * levels[x * levels.count / width] : 512
                row[x] = UInt16(code.rounded()) << 6
            }
        }
    }
    return buffer
}

private func draw(_ pattern: Pattern, in context: CGContext, width: Int, height: Int) {
    context.setFillColor(gray: 0.5, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard pattern == .checkerboard else { return }
    let square = 8
    for y in stride(from: 0, to: height, by: square) {
        for x in stride(from: 0, to: width, by: square) where (x / square + y / square) % 2 == 0 {
            context.setFillColor(gray: (x / square) % 4 == 0 ? 0 : 1, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: square, height: square))
        }
    }
}

/// Unwraps an optional result of a Core Graphics call or throws.
private func require<T>(_ value: T?) throws -> T {
    guard let value else { throw CocoaError(.fileWriteUnknown) }
    return value
}
