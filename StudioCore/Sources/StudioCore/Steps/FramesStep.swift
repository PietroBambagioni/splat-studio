import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Index of the extracted frames, written to `frames/frames.json`.
public struct FrameIndex: Codable, Equatable, Sendable {
    public static let fileName = "frames.json"

    public struct Frame: Codable, Equatable, Sendable {
        /// File name in the frames directory.
        public var name: String
        /// Name of the source file in `source/`.
        public var source: String
        /// Presentation time in the source video, in seconds; nil for photos.
        public var time: Double?
        /// Candidates of one video with the same group compete in the blur step, which keeps the
        /// sharpest. Nil for photos, which are always kept.
        public var group: Int?
    }

    public var frames: [Frame]
}

/// What a source file is, by its extension: the frames step extracts frames from videos and
/// normalizes photos, and nothing else can be imported.
enum SourceKind {
    case video
    case photo

    init?(_ url: URL) {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .movie) {
            self = .video
        } else if type.conforms(to: .image) {
            self = .photo
        } else {
            return nil
        }
    }
}

public enum FramesError: Error, Equatable, LocalizedError {
    case invalidParameters
    case unsupportedSource(name: String)
    case noVideoTrack(name: String)
    case emptyVideo(name: String)
    /// The video goes on, but no frame after this time could be decoded.
    case unreadableAfter(name: String, seconds: Double)
    /// Two sources produce the same frame name, e.g. `A.MOV` and `A.MP4`.
    case duplicateFrameName(String)
    case noFrames

    public var errorDescription: String? {
        switch self {
        case .invalidParameters: "The frame parameters are out of range."
        case .unsupportedSource(let name): "\(name) is neither a video nor a photo: remove it from the sources."
        case .noVideoTrack(let name): "\(name) has no video track."
        case .emptyVideo(let name): "\(name) has no frames."
        case .unreadableAfter(let name, let seconds):
            "\(name) cannot be read after \(seconds.formatted(.number.precision(.fractionLength(1)))) s: the file is damaged. Copy it again from the camera."
        case .duplicateFrameName(let name): "Two sources give the frame name \(name): rename one of them."
        case .noFrames: "The sources gave no frames."
        }
    }
}

/// Extracts frames from videos and normalizes photos into upright sRGB JPEGs.
///
/// Videos are decoded in one sequential pass through a video composition, which applies the
/// track's rotation. HLG video (the iPhone's HDR format, also as Dolby Vision 8.4) is read as the
/// HLG signal and converted by `HLGToSDR`; other HDR formats (PQ) are tone-mapped to Rec.709 by
/// AVFoundation. Candidates are sampled at uniform intervals, `candidatesPerFrame` per kept frame.
public struct FramesStep: PipelineStep {
    public struct Parameters: Codable, Equatable, Sendable {
        /// Frames kept from all videos after the blur step, split in proportion to duration.
        public var targetFrames: Int
        /// Candidates extracted per kept frame; the blur step keeps the sharpest of each group.
        public var candidatesPerFrame: Int
        /// Longest side of the output images, in pixels. Smaller images are not upscaled.
        public var maxDimension: Int

        public init(targetFrames: Int = 250, candidatesPerFrame: Int = 2, maxDimension: Int = 1920) {
            self.targetFrames = targetFrames
            self.candidatesPerFrame = candidatesPerFrame
            self.maxDimension = maxDimension
        }
    }

    public let id = StepID.frames
    public let version = 4
    public var parameters: Parameters

    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    @concurrent public func run(input: URL, output: URL, progress: StepReporter) async throws {
        guard parameters.targetFrames > 0, parameters.candidatesPerFrame > 0, parameters.maxDimension > 0 else {
            throw FramesError.invalidParameters
        }
        var videos: [(url: URL, duration: CMTime)] = []
        var photos: [URL] = []
        for url in try FileManager.default.contentsOfDirectory(
            at: input, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            switch SourceKind(url) {
            case .video:
                let duration = try await AVURLAsset(url: url).load(.duration)
                guard duration.seconds > 0 else { throw FramesError.emptyVideo(name: url.lastPathComponent) }
                videos.append((url, duration))
            case .photo:
                photos.append(url)
            case nil:
                throw FramesError.unsupportedSource(name: url.lastPathComponent)
            }
        }

        var frames: [FrameIndex.Frame] = []
        let totalSeconds = videos.reduce(0) { $0 + $1.duration.seconds }
        let kept = videos.map {
            max(1, Int((Double(parameters.targetFrames) * $0.duration.seconds / totalSeconds).rounded()))
        }
        let total = Double(kept.reduce(0, +) * parameters.candidatesPerFrame + photos.count)
        let report = { (done: Int) in progress("Extracting frames", fraction: Double(done) / total) }
        var nextGroup = 0
        for (video, kept) in zip(videos, kept) {
            frames += try await extract(
                video.url, duration: video.duration, candidates: kept * parameters.candidatesPerFrame,
                firstGroup: nextGroup, into: output
            ) { [done = frames.count] in report(done + $0) }
            nextGroup += kept
        }
        for photo in photos {
            report(frames.count)
            try Task.checkCancellation()
            let name = photo.deletingPathExtension().lastPathComponent + ".jpg"
            try Imaging.writeJPEG(
                try Imaging.photo(at: photo, maxDimension: parameters.maxDimension), to: output.appending(path: name),
                properties: try Imaging.cameraProperties(of: photo))
            frames.append(.init(name: name, source: photo.lastPathComponent, time: nil, group: nil))
        }
        guard !frames.isEmpty else { throw FramesError.noFrames }
        var names = Set<String>()
        for frame in frames where !names.insert(frame.name).inserted {
            throw FramesError.duplicateFrameName(frame.name)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(FrameIndex(frames: frames)).write(to: output.appending(path: FrameIndex.fileName))
    }

    /// `extracted` gets the number of frames written so far.
    private func extract(
        _ url: URL, duration: CMTime, candidates: Int, firstGroup: Int, into output: URL,
        extracted: (Int) -> Void
    ) async throws -> [FrameIndex.Frame] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FramesError.noVideoTrack(name: url.lastPathComponent)
        }
        let hlg = try await track.load(.formatDescriptions).contains {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        }
        // The configuration built from the asset applies the track's preferred transform, so
        // portrait videos come out upright. For HLG it keeps the signal; otherwise requesting
        // Rec.709 makes AVFoundation tone-map HDR.
        var configuration = try await AVVideoComposition.Configuration(for: asset)
        configuration.colorPrimaries = hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2
        configuration.colorTransferFunction = hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2
        configuration.colorYCbCrMatrix = hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
        // One output frame per candidate interval: frames at 0, d, 2d, … with d = duration / n.
        // The configuration built from the asset times frames by the source track, which would
        // emit every source frame and ignore `frameDuration`.
        // Microsecond precision: multiplying the movie timescale could overflow Int32.
        configuration.frameDuration = CMTime(seconds: duration.seconds / Double(candidates), preferredTimescale: 1_000_000)
        configuration.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid

        let reader = try AVAssetReader(asset: asset)
        let trackOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: hlg ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            ])
        trackOutput.videoComposition = AVVideoComposition(configuration: configuration)
        let provider = reader.outputProvider(for: trackOutput)
        try reader.start()
        defer { reader.cancelReading() }

        let stem = url.deletingPathExtension().lastPathComponent
        var frames: [FrameIndex.Frame] = []
        // One frame more can come when the duration is no multiple of the interval.
        while frames.count < candidates, let sample = try await provider.next() {
            try Task.checkCancellation()
            let image = try sample.withUnsafeSampleBuffer { buffer in
                try buffer.imageBuffer.map {
                    hlg
                        ? try HLGToSDR.image(from: $0, maxDimension: parameters.maxDimension)
                        : try Imaging.image(from: $0, maxDimension: parameters.maxDimension)
                }
            }
            guard let image else { continue }
            let index = frames.count
            let name = "\(stem)_\(String(format: "%05d", index + 1)).jpg"
            try Imaging.writeJPEG(image, to: output.appending(path: name))
            frames.append(.init(
                name: name, source: url.lastPathComponent, time: sample.presentationTimeStamp.seconds,
                group: firstGroup + index / parameters.candidatesPerFrame))
            extracted(frames.count)
        }
        // At a damaged stretch the reader ends as if the video were over, with no error. The last sample can
        // come long before the end of the track, in a recording of a still screen, or after it, in a trimmed video.
        let lastSample = track.makeSampleCursorAtLastSampleInDecodeOrder()?.presentationTimeStamp.seconds ?? .infinity
        let end = min(try await track.load(.timeRange).end.seconds, lastSample), last = frames.last?.time ?? 0
        guard end - last < 0.5 + 2 * duration.seconds / Double(candidates) else {
            throw FramesError.unreadableAfter(name: url.lastPathComponent, seconds: last)
        }
        return frames
    }
}
