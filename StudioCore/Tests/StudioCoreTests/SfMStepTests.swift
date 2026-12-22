import Foundation
import ImageIO
import Synchronization
import Testing
@testable import StudioCore

struct SfMStepTests {
    @Test func progressFromCOLMAPLogLines() throws {
        // Lines as COLMAP 4.2.1 prints them with --log_color 0.
        let cases: [(String, String, Double?)] = [
            ("I20261210 00:24:03.432778 0x16c293000 feature_extraction.cc:270] Processed file [1/250]", "Extracting features", 1.0 / 250),
            ("I20261210 00:52:41.1 0x16b913000 pairing.cc:996] Processing batch [3/10]", "Verifying matches", 0.2),
            ("I20261210 09:10:00.1 0x1 incremental_pipeline.cc:620] Registering image #99 (num_reg_frames=87)", "Mapping", 87.0 / 250),
        ]
        for (line, stage, fraction) in cases {
            let parsed = try #require(SfMStep.progress(in: line, images: 250), "\(line)")
            #expect(parsed.stage == stage)
            #expect(parsed.fraction == fraction)
        }
        #expect(SfMStep.progress(in: "I2026 sift.cc:764] Creating SIFT CPU feature extractor", images: 250) == nil)
        #expect(SfMStep.progress(in: "Processed file [x/250]", images: 250) == nil)
        #expect(SfMStep.progress(in: "Processing batch [3/0]", images: 250) == nil)
        #expect(SfMStep.progress(in: "incremental_pipeline.cc:620] Registering image #1 (num_reg_frames=2)", images: 0) == nil)
    }

    @Test func sequentialPairsFollowCOLMAP() {
        // COLMAP 4.2.1, quadratic overlap: in name order, image i with i + 1, 2, 4… 2^(overlap-1).
        #expect(SfMStep.sequentialPartners(names: ["0", "1", "2", "3", "4", "5"], overlap: 3)
            == [[1, 2, 4], [2, 3, 5], [3, 4], [4, 5], [5], []])
        #expect(SfMStep.sequentialPartners(names: (0..<1000).map { String(format: "%04d", $0) }, overlap: 10)[0]
            == [1, 2, 4, 8, 16, 32, 64, 128, 256, 512])
        // Indices refer to the given order; pairing follows the names, compared byte by byte.
        #expect(SfMStep.sequentialPartners(names: ["c", "a", "b", "B"], overlap: 1) == [[], [2], [0], [1]])
    }

    @Test func framesAreGroupedByCamera() throws {
        let sandbox = try Sandbox()
        func photo(_ name: String, width: Int, height: Int, model: String?, focal35: Int = 26) throws -> URL {
            let url = sandbox.folder.appending(path: name)
            let camera: [CFString: Any] = model.map {
                [
                    kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: $0],
                    kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLength: 5.1, kCGImagePropertyExifFocalLenIn35mmFilm: focal35],
                ]
            } ?? [:]
            try writePhoto(to: url, width: width, height: height, properties: camera)
            return url
        }
        func folder(_ url: URL, time: Double? = nil, source: String? = nil) throws -> String {
            let frame = FrameIndex.Frame(name: url.lastPathComponent, source: source ?? url.lastPathComponent, time: time, group: nil)
            return try SfMStep.cameraFolder(of: frame, image: url)
        }

        // Video frames: one camera per video, whatever their metadata.
        #expect(try folder(photo("v.jpg", width: 32, height: 16, model: nil), time: 1.5, source: "IMG_1.MOV") == "IMG_1.MOV")
        // Photos: one camera per make, model, focal length and size, as COLMAP groups them by EXIF.
        let wide = try folder(photo("a.jpg", width: 64, height: 32, model: "iPhone 13"))
        #expect(wide == "Apple iPhone 13 26mm 64x32")
        #expect(try folder(photo("b.jpg", width: 64, height: 32, model: "iPhone 13")) == wide)
        #expect(try folder(photo("c.jpg", width: 32, height: 64, model: "iPhone 13")) != wide)
        #expect(try folder(photo("d.jpg", width: 64, height: 32, model: "iPhone 13", focal35: 13)) != wide)
        #expect(try folder(photo("e.jpg", width: 64, height: 32, model: "iPhone 13/Pro")) == "Apple iPhone 13-Pro 26mm 64x32")
        // Photos without camera metadata: one camera per size.
        #expect(try folder(photo("f.jpg", width: 64, height: 32, model: nil)) == "Photos 64x32")
    }

    @Test func mapperRegistersLeniently() {
        // Relaxed registration keeps video in one model (see `DECISIONS.md`, 2026-12-10).
        let options = SfMStep.mapperOptions
        #expect(options.contains(["--Mapper.abs_pose_min_num_inliers", "10"]))
        #expect(options.contains(["--Mapper.abs_pose_min_inlier_ratio", "0.1"]))
        #expect(options.contains(["--Mapper.max_reg_trials", "5"]))
    }

    @Test func globalBundleAdjustmentSkipsRedundantPointsAndRunsLessOften() {
        // 2.6x faster mapping on the 1000 frames of IMG_2065, same cameras (see `DECISIONS.md`, 2026-12-22).
        let options = SfMStep.mapperOptions
        #expect(options.contains(["--Mapper.ba_global_ignore_redundant_points3D", "1"]))
        #expect(options.contains(["--Mapper.ba_global_frames_ratio", "1.3"]))
        #expect(options.contains(["--Mapper.ba_global_points_ratio", "1.3"]))
        // Flags and values alternate.
        #expect(options.count % 2 == 0)
        #expect(stride(from: 0, to: options.count, by: 2).allSatisfy { options[$0].hasPrefix("--Mapper.") })
    }

    @Test func automaticMatchingAddsLoopPairsForVideoAndIsExhaustiveForPhotos() {
        let video = FrameIndex.Frame(name: "v_00001.jpg", source: "v.mov", time: 0.5, group: 0)
        let photo = FrameIndex.Frame(name: "p.jpg", source: "p.jpg", time: nil, group: nil)
        #expect(SfMStep.Parameters().matcher == .automatic)
        #expect(SfMStep.pairing(.automatic, for: [video, video]) == .sequentialAndLoops)
        #expect(SfMStep.pairing(.automatic, for: [photo, photo]) == .exhaustive)
        #expect(SfMStep.pairing(.automatic, for: [photo, video]) == .sequentialAndLoops)
        #expect(SfMStep.pairing(.exhaustive, for: [video]) == .exhaustive)
        #expect(SfMStep.pairing(.sequential, for: [video]) == .sequential)
        #expect(SfMStep.pairing(.sequential, for: [photo]) == .sequential)
    }

    @Test func missingFrameIndexFails() async throws {
        let sandbox = try Sandbox()
        await #expect(throws: SfMError.missingFrameIndex) {
            try await SfMStep().run(input: sandbox.folder, output: sandbox.sources, progress: .ignored)
        }
    }
}

/// Runs frames, blur, SfM and undistortion on a real capture: a video, or a folder whose files
/// are all imported (photos). Needs COLMAP; takes minutes.
///
///     STUDIOCORE_SFM_MEDIA=/path/to/video.mov STUDIOCORE_SFM_OUT=/path/to/new/folder \
///         [STUDIOCORE_SFM_MATCHER=exhaustive] [STUDIOCORE_SFM_TARGET_FRAMES=1000] \
///         [STUDIOCORE_SFM_CANDIDATES=4] swift test --filter RealSfMCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_SFM_OUT"] != nil))
struct RealSfMCheck {
    @Test func reconstructsRealCapture() async throws {
        let environment = ProcessInfo.processInfo.environment
        let media = URL(filePath: try #require(environment["STUDIOCORE_SFM_MEDIA"]))
        let root = URL(filePath: try #require(environment["STUDIOCORE_SFM_OUT"]))
        let store = try ProjectStore.create(at: root, name: media.deletingPathExtension().lastPathComponent)
        let isFolder = (try? media.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let files = isFolder
            ? try FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            : [media]
        for file in files { try await store.importSource(at: file) }

        let stages = Mutex<[String]>([])
        let clock = ContinuousClock()
        let start = clock.now
        let matcher = environment["STUDIOCORE_SFM_MATCHER"].flatMap(SfMStep.Matcher.init(rawValue:)) ?? .automatic
        let sfm = SfMStep(parameters: .init(matcher: matcher))
        var framesParameters = FramesStep.Parameters()
        if let value = environment["STUDIOCORE_SFM_TARGET_FRAMES"] { framesParameters.targetFrames = try #require(Int(value)) }
        if let value = environment["STUDIOCORE_SFM_CANDIDATES"] { framesParameters.candidatesPerFrame = try #require(Int(value)) }
        try await store.run([FramesStep(parameters: framesParameters), BlurStep(), sfm, UndistortStep()]) { progress in
            guard progress.step == .sfm || progress.step == .undistort else { return }
            stages.withLock { if $0.last != progress.stage { $0.append(progress.stage) } }
        }
        let report = try JSONDecoder().decode(
            SfMReport.self, from: Data(contentsOf: root.appending(path: "colmap/\(SfMReport.fileName)")))
        let largest = try #require(report.models.first)
        print("""
            sfm: \(report.models.count) models, largest \(largest.registeredImages)/\(report.images) images, \
            \(largest.points) points, \(largest.meanReprojectionError) px, total \(clock.now - start)
            stages: \(stages.withLock { $0 })
            """)
        #expect(Double(largest.registeredImages) >= 0.95 * Double(report.images))
        #expect(report.colmap == (try await ToolIdentity.colmap(ToolRunner.locate("colmap"))))

        // The trainer's input: PINHOLE cameras in sparse/0, one image per registered image.
        let dataset = root.appending(path: "dataset")
        let undistorted = try ColmapModel.read(from: dataset.appending(path: "sparse/0"))
        #expect(undistorted.cameras.allSatisfy { $0.model == .pinhole })
        #expect(undistorted.images.count == largest.registeredImages)
        for image in undistorted.images {
            #expect(FileManager.default.fileExists(atPath: dataset.appending(path: "images/\(image.name)").path(percentEncoded: false)))
        }
        #expect(!FileManager.default.fileExists(atPath: dataset.appending(path: "stereo").path(percentEncoded: false)))
    }
}

/// Cancels the SfM step of a real project while COLMAP extracts features, then reruns it. The
/// project must have frames and blur done; it is changed, so pass a copy (`cp -c -R`).
///
///     STUDIOCORE_CANCEL_PROJECT=/path/to/project/copy swift test --filter RealSfMCancelCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_CANCEL_PROJECT"] != nil))
struct RealSfMCancelCheck {
    @Test func cancelledStepFailsAndRerunSucceeds() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["STUDIOCORE_CANCEL_PROJECT"]))
        let store = try ProjectStore.open(at: root)
        let steps: [any PipelineStep] = [FramesStep(), BlurStep(), SfMStep()]
        let colmapPIDs = { () -> Set<String> in
            let output = Pipe()
            let pgrep = Process()
            pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
            pgrep.arguments = ["-x", "colmap"]
            pgrep.standardOutput = output
            try? pgrep.run()
            pgrep.waitUntilExit()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return Set(text.split(separator: "\n").map(String.init))
        }
        let before = colmapPIDs()

        let started = Mutex(false)
        let run = Task { try await store.run(steps) { if $0.step == .sfm, ($0.fraction ?? 0) > 0.2 { started.withLock { $0 = true } } } }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(100)) }
        let cancelled = ContinuousClock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        print("cancel: returned \(ContinuousClock.now - cancelled) after cancelling")

        let record = try #require(await store.manifest.steps[.sfm])
        #expect(record.status == .failed)
        #expect(record.error == "cancelled")
        #expect(colmapPIDs().subtracting(before).isEmpty, "COLMAP must not outlive the step")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))
            .filter { $0.contains(ProjectStore.temporaryMarker) }
        #expect(leftovers.isEmpty)

        let executed = try await store.run(steps)
        #expect(executed == [.sfm])
        #expect(await store.manifest.steps[.sfm]?.status == .done)
        let report = try JSONDecoder().decode(
            SfMReport.self, from: Data(contentsOf: root.appending(path: "colmap/\(SfMReport.fileName)")))
        let largest = try #require(report.models.first)
        print("cancel: rerun registered \(largest.registeredImages)/\(report.images)")
        #expect(Double(largest.registeredImages) >= 0.95 * Double(report.images))
        #expect(report.colmap == (try await ToolIdentity.colmap(ToolRunner.locate("colmap"))))
    }
}
