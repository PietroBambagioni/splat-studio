import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import StudioCore

@Suite struct FramesStepTests {
    /// Runs the step on the files in `sources/` and returns the index and the output directory.
    private func runStep(_ parameters: FramesStep.Parameters, in sandbox: borrowing Sandbox) async throws -> (FrameIndex, URL) {
        let output = sandbox.folder.appending(path: "frames-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try await FramesStep(parameters: parameters).run(input: sandbox.sources, output: output, progress: .ignored)
        let index = try JSONDecoder().decode(
            FrameIndex.self, from: Data(contentsOf: output.appending(path: FrameIndex.fileName)))
        return (index, output)
    }

    @Test func samplesCandidatesUniformly() async throws {
        let sandbox = try Sandbox()
        try await writeVideo(to: sandbox.sources.appending(path: "clip.mov"), width: 320, height: 180, fps: 30, frameCount: 60)

        let (index, output) = try await runStep(.init(targetFrames: 5, candidatesPerFrame: 2), in: sandbox)
        #expect(index.frames.count == 10)
        #expect(index.frames.map(\.group) == [0, 0, 1, 1, 2, 2, 3, 3, 4, 4])
        let times = index.frames.compactMap(\.time)
        for (time, expected) in zip(times, stride(from: 0.0, to: 2.0, by: 0.2)) {
            #expect(abs(time - expected) < 1.0 / 30, "frame at \(time) s, expected \(expected) s")
        }
        #expect(index.frames.first?.name == "clip_00001.jpg")
        #expect(try Imaging.pixelSize(of: output.appending(path: "clip_00001.jpg")) == (320, 180))
    }

    @Test func appliesTrackRotation() async throws {
        let sandbox = try Sandbox()
        // A portrait recording: stored landscape, displayed rotated by 90°.
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        try await writeVideo(
            to: sandbox.sources.appending(path: "portrait.mov"), width: 320, height: 180, fps: 30, frameCount: 30,
            transform: rotation)

        let (index, output) = try await runStep(.init(targetFrames: 2, candidatesPerFrame: 1), in: sandbox)
        let first = try #require(index.frames.first)
        #expect(try Imaging.pixelSize(of: output.appending(path: first.name)) == (180, 320))
    }

    @Test func downscalesToMaxDimension() async throws {
        let sandbox = try Sandbox()
        try await writeVideo(to: sandbox.sources.appending(path: "clip.mov"), width: 320, height: 180, fps: 30, frameCount: 30)

        let (index, output) = try await runStep(.init(targetFrames: 1, candidatesPerFrame: 1, maxDimension: 160), in: sandbox)
        #expect(try Imaging.pixelSize(of: output.appending(path: index.frames[0].name)) == (160, 90))
    }

    @Test func splitsTargetFramesByDuration() async throws {
        let sandbox = try Sandbox()
        try await writeVideo(to: sandbox.sources.appending(path: "a.mov"), width: 160, height: 90, fps: 30, frameCount: 60)
        try await writeVideo(to: sandbox.sources.appending(path: "b.mov"), width: 160, height: 90, fps: 30, frameCount: 30)

        let (index, _) = try await runStep(.init(targetFrames: 3, candidatesPerFrame: 1), in: sandbox)
        #expect(index.frames.map(\.source) == ["a.mov", "a.mov", "b.mov"])
        #expect(index.frames.map(\.group) == [0, 1, 2])
    }

    /// The composition gives one more frame than asked when the duration is no multiple of the interval.
    @Test(arguments: [(31, 8, 2), (100, 8, 3), (77, 6, 1)])
    func everyVideoGivesTheCandidatesAskedFor(frameCount: Int, targetFrames: Int, candidates: Int) async throws {
        let sandbox = try Sandbox()
        for name in ["a.mov", "b.mov"] {
            try await writeVideo(to: sandbox.sources.appending(path: name), width: 160, height: 90, fps: 30, frameCount: frameCount)
        }
        let (index, _) = try await runStep(.init(targetFrames: targetFrames, candidatesPerFrame: candidates), in: sandbox)
        #expect(index.frames.map(\.group) == (0..<targetFrames * candidates).map { $0 / candidates })
        #expect(index.frames.map(\.source) == (0..<targetFrames * candidates).map { $0 < targetFrames * candidates / 2 ? "a.mov" : "b.mov" })
    }

    @Test func aVideoWithFewerFramesThanCandidatesGivesThemAll() async throws {
        let sandbox = try Sandbox()
        try await writeVideo(to: sandbox.sources.appending(path: "clip.mov"), width: 160, height: 90, fps: 30, frameCount: 10)
        let (index, _) = try await runStep(.init(targetFrames: 40, candidatesPerFrame: 1), in: sandbox)
        #expect(index.frames.count == 10)
    }

    /// AVAssetReader ends at a damaged stretch as if the video were over, with no error.
    @Test func aDamagedVideoFails() async throws {
        let sandbox = try Sandbox()
        let url = sandbox.sources.appending(path: "clip.mov")
        try await writeVideo(to: url, width: 640, height: 360, fps: 30, frameCount: 120)
        var data = try Data(contentsOf: url)
        let start = data.count * 4 / 10, length = data.count / 5
        data.replaceSubrange(start..<start + length, with: Data(count: length))
        try data.write(to: url)
        await #expect {
            try await runStep(.init(targetFrames: 20, candidatesPerFrame: 1), in: sandbox)
        } throws: { error in
            guard case FramesError.unreadableAfter(name: "clip.mov", let seconds) = error else { return false }
            return seconds > 1 && seconds < 3
        }
    }

    @Test func photosAreUprightAndUngrouped() async throws {
        let sandbox = try Sandbox()
        try writePhoto(to: sandbox.sources.appending(path: "photo.jpg"), width: 64, height: 32, orientation: 6)

        let (index, output) = try await runStep(.init(), in: sandbox)
        #expect(index.frames == [.init(name: "photo.jpg", source: "photo.jpg", time: nil, group: nil)])
        #expect(try Imaging.pixelSize(of: output.appending(path: "photo.jpg")) == (32, 64))
    }

    @Test func photosKeepTheirCameraButNotTheirLocation() async throws {
        let sandbox = try Sandbox()
        try writePhoto(
            to: sandbox.sources.appending(path: "photo.jpg"), width: 64, height: 32, orientation: 6,
            properties: [
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 13"],
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifFocalLength: 5.1, kCGImagePropertyExifFocalLenIn35mmFilm: 26,
                    kCGImagePropertyExifDateTimeOriginal: "2026:12:10 10:00:00",
                ],
                kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 43.7, kCGImagePropertyGPSLatitudeRef: "N"],
            ])

        let (_, output) = try await runStep(.init(), in: sandbox)
        let source = try #require(CGImageSourceCreateWithURL(output.appending(path: "photo.jpg") as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let exif = try #require(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect(tiff[kCGImagePropertyTIFFMake] as? String == "Apple")
        #expect(tiff[kCGImagePropertyTIFFModel] as? String == "iPhone 13")
        #expect(exif[kCGImagePropertyExifFocalLength] as? Double == 5.1)
        #expect(exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int == 26)
        #expect(exif[kCGImagePropertyExifDateTimeOriginal] == nil)
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        // The pixels are already upright.
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    @Test func hlgVideoIsConvertedByHLGToSDR() async throws {
        let sandbox = try Sandbox()
        // Expected SDR values from the numpy reference (spike/scripts/check_hlg_tonemap.py).
        // AVFoundation's own conversion would give about 150 for HDR reference white (75% HLG).
        let bands: [(level: Double, expected: Double)] = [(0.25, 76.0), (0.5, 138.8), (0.75, 229.6), (1.0, 255)]
        let (width, height) = (512, 128)
        try await writeHLGVideo(
            to: sandbox.sources.appending(path: "hdr.mov"), width: width, height: height, frameCount: 10,
            levels: bands.map(\.level))

        let (index, output) = try await runStep(.init(targetFrames: 1, candidatesPerFrame: 1), in: sandbox)
        let (imageWidth, pixels) = try rgbaPixels(of: output.appending(path: index.frames[0].name))
        #expect(imageWidth == width)
        for (band, (level, expected)) in bands.enumerated() {
            let offset = ((height / 2) * width + (2 * band + 1) * width / (2 * bands.count)) * 4
            for channel in 0..<3 {
                #expect(abs(Double(pixels[offset + channel]) - expected) <= 3, "HLG \(level), channel \(channel)")
            }
        }
    }

    @Test func rejectsUnsupportedSource() async throws {
        let sandbox = try Sandbox()
        try write("not media", to: sandbox.sources.appending(path: "notes.txt"))
        await #expect(throws: FramesError.unsupportedSource(name: "notes.txt")) {
            try await runStep(.init(), in: sandbox)
        }
    }
}
