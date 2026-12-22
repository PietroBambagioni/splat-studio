import Foundation
import ImageIO

/// Result of the SfM step, written to `colmap/sfm.json`.
public struct SfMReport: Codable, Equatable, Sendable {
    public static let fileName = "sfm.json"

    public struct Model: Codable, Equatable, Sendable {
        /// Relative to the step's output, e.g. `sparse/0`.
        public var path: String
        public var registeredImages: Int
        public var points: Int
        /// Pixels, as COLMAP's `model_analyzer` reports it.
        public var meanReprojectionError: Double
    }

    /// Images given to COLMAP.
    public var images: Int
    /// Largest first. COLMAP 4.2 writes one model per connected part of the view graph.
    public var models: [Model]
    /// The COLMAP build that made the models; nil in reports written before it was recorded.
    public var colmap: ToolIdentity?
}

public enum SfMError: Error, Equatable, LocalizedError {
    case missingFrameIndex
    case invalidParameters
    case noModel

    public var errorDescription: String? {
        switch self {
        case .missingFrameIndex: "The blur step's output has no frame index; run the blur step again."
        case .invalidParameters: "The SfM parameters are out of range."
        case .noModel: "COLMAP could not register the images into any model."
        }
    }
}

/// Sparse reconstruction: SIFT features, matching and geometric verification on the GPU, then COLMAP's
/// incremental mapper.
///
/// `SIFTExtractor` gives COLMAP's own features about 10 times faster than its CPU extractor (see
/// `DECISIONS.md`). COLMAP's `feature_importer` makes the database around them.
///
/// Video frames are matched with their sequential pairs plus the loop pairs a preemptive pass finds
/// (`loopPairs`): sequential pairs alone split a room filmed with fast turns into pieces, and
/// matching every pair took 3 hours on 1000 frames (see `DECISIONS.md`).
///
/// The incremental mapper, not `global_mapper` (GLOMAP): rotation averaging flipped 80-100 truck
/// cameras and folded IMG_2006 under exhaustive matching. The relaxed registration (10 inliers,
/// ratio 0.1, 5 trials) keeps video in one model, where the defaults split IMG_2006 into three.
///
/// Output: `images/<camera>/<frame>` (APFS clones of the selected frames, one folder and one
/// COLMAP camera per `cameraFolder`), `database.db`, `sparse/<n>/`, `sfm.json` and `logs/`.
public struct SfMStep: PipelineStep {
    public enum Matcher: String, Codable, Sendable {
        /// Sequential pairs plus loop pairs when any frame comes from a video, exhaustive when all
        /// are photos.
        case automatic
        /// Each frame, in name order, against the frames 1, 2, 4… 2^(overlap-1) places later, as
        /// COLMAP's sequential pairing with quadratic overlap: for video.
        case sequential
        /// Every pair. COLMAP's own CPU brute force took an hour for 250 frames.
        case exhaustive
    }

    public struct Parameters: Codable, Equatable, Sendable {
        public var matcher: Matcher
        public var overlap: Int

        public init(matcher: Matcher = .automatic, overlap: Int = 10) {
            self.matcher = matcher
            self.overlap = overlap
        }
    }

    public static let imagesDirectory = "images"

    /// COLMAP 4.2 takes the first SIGTERM as a request to stop at its next safe point and save
    /// partial results (its feature extraction ran on for 8 s). A cancelled step discards its output
    /// anyway, so COLMAP gets SIGKILL soon after.
    static let colmapGracePeriod: Duration = .milliseconds(500)

    /// The pairs a run matches.
    enum Pairing: Equatable {
        case sequential
        /// Sequential pairs and `loopPairs`.
        case sequentialAndLoops
        case exhaustive
    }

    /// The pairs `requested` resolves to. Automatic matching adds loop pairs to the sequential
    /// ones when there is a sequence to follow, mixed projects included, and matches every pair
    /// of photos: matching every pair costs hours on a long video (see `DECISIONS.md`).
    static func pairing(_ requested: Matcher, for frames: [FrameIndex.Frame]) -> Pairing {
        switch requested {
        case .automatic: frames.allSatisfy { $0.time == nil } ? .exhaustive : .sequentialAndLoops
        case .sequential: .sequential
        case .exhaustive: .exhaustive
        }
    }

    /// The incremental mapper's options beyond COLMAP's defaults. Relaxed registration (10 inliers,
    /// ratio 0.1, 5 trials) keeps video in one model. Global bundle adjustment leaves out redundant
    /// points (COLMAP's experimental landmark pruning) and runs after the model grows by 30%
    /// instead of 10%: 2.6× faster mapping on 1000 frames, same cameras (see `DECISIONS.md`). Bundle
    /// adjustments run on all threads above 3,000 residuals instead of 50,000, which pays off with
    /// the Ceres of the app's COLMAP.
    static let mapperOptions = [
        "--Mapper.abs_pose_min_num_inliers", "10", "--Mapper.abs_pose_min_inlier_ratio", "0.1",
        "--Mapper.max_reg_trials", "5",
        "--Mapper.ba_global_ignore_redundant_points3D", "1",
        "--Mapper.ba_global_frames_ratio", "1.3", "--Mapper.ba_global_points_ratio", "1.3",
        "--Mapper.ba_min_num_residuals_for_cpu_multi_threading", "3000",
    ]

    /// Features per image in the preemptive pass, and matches among them for a loop pair. Chosen
    /// on the 1000 frames of IMG_2065 and checked on IMG_2006 (see `DECISIONS.md`).
    static let loopFeatures = 512
    static let loopMinMatches = 8

    /// Pairs worth matching in full, as preemptive matching finds them (Wu, 3DV 2013): every pair
    /// matched on the `features` largest-scale features of its images, kept with `minMatches` or
    /// more matches. Returns index pairs into `images`, the smaller first. `scales` are keypoint
    /// scales by image id (`ColmapDatabase.keypointScales()`).
    static func loopPairs(
        _ images: [ColmapDatabase.Descriptors], scales: [Int64: [Float]], features: Int = loopFeatures,
        minMatches: Int = loopMinMatches, progress: (Double) -> Void = { _ in }
    ) throws -> [(Int, Int)] {
        let largest = try images.map { try $0.largestScale(features, scales: scales[$0.imageID] ?? []) }
        let index = Dictionary(uniqueKeysWithValues: images.enumerated().map { ($1.imageID, $0) })
        return try GPUMatcher(options: .init(minMatches: minMatches)).matchExhaustive(largest, progress: progress)
            .compactMap { pair in index[pair.a].flatMap { a in index[pair.b].map { (a, $0) } } }
    }

    /// `sequential` partners (as `sequentialPartners` gives them) joined with `loops`, each pair
    /// once, under its smaller index.
    static func joinedPartners(_ sequential: [[Int]], loops: [(Int, Int)]) -> [[Int]] {
        var partners = Array(repeating: Set<Int>(), count: sequential.count)
        for (image, list) in sequential.enumerated() {
            for other in list { partners[min(image, other)].insert(max(image, other)) }
        }
        for (a, b) in loops where a != b { partners[min(a, b)].insert(max(a, b)) }
        return partners.map { $0.sorted() }
    }

    /// The sequential pairs of COLMAP 4.2.1 (`SequentialPairGenerator`, quadratic overlap, no rigs):
    /// in name order (bytes, as `std::string` compares), image i with i + 2^k for k < `overlap`.
    /// Returns, for each image in the given order, the indices of its partners, ascending.
    static func sequentialPartners(names: [String], overlap: Int) -> [[Int]] {
        let order = names.indices.sorted { names[$0].utf8.lexicographicallyPrecedes(names[$1].utf8) }
        var partners = Array(repeating: [Int](), count: names.count)
        for (position, image) in order.enumerated() {
            for power in 0..<overlap {
                let other = position + (1 << power)
                guard other < order.count else { break }
                partners[image].append(order[other])
            }
        }
        return partners.map { $0.sorted() }
    }

    /// The folder, and so the COLMAP camera, of a frame. Frames of a video share the video's
    /// camera. Photos are grouped as COLMAP groups them by EXIF (make, model, focal length, size),
    /// and photos without that metadata by size alone: they usually come from one export.
    static func cameraFolder(of frame: FrameIndex.Frame, image: URL) throws -> String {
        guard frame.time == nil else { return frame.source }
        let properties = try Imaging.properties(of: image)
        guard let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw ImagingError.unreadableImage(path: image.path(percentEncoded: false)) }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let trimmed = { (value: Any?) in
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(["\0"]))
        }
        let focal35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double).flatMap { $0 > 0 ? $0 : nil }
        guard let make = trimmed(tiff?[kCGImagePropertyTIFFMake]), !make.isEmpty,
              let model = trimmed(tiff?[kCGImagePropertyTIFFModel]), !model.isEmpty,
              let focal = focal35 ?? exif?[kCGImagePropertyExifFocalLength] as? Double
        else { return "Photos \(width)x\(height)" }
        return "\(make) \(model) \(String(format: "%g", focal))mm \(width)x\(height)"
            .replacing("/", with: "-").replacing(":", with: "-")
    }
    public static let sparseDirectory = "sparse"

    public let id = StepID.sfm
    public let version = 10
    public var parameters: Parameters

    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    public func toolIdentity() async throws -> ToolIdentity? {
        try await .colmap(ToolRunner.colmap())
    }

    @concurrent public func run(input: URL, output: URL, progress: StepReporter) async throws {
        guard parameters.overlap > 0 else { throw SfMError.invalidParameters }
        let indexURL = input.appending(path: FrameIndex.fileName)
        guard FileManager.default.fileExists(atPath: indexURL.path(percentEncoded: false)) else {
            throw SfMError.missingFrameIndex
        }
        let frames = try JSONDecoder().decode(FrameIndex.self, from: Data(contentsOf: indexURL)).frames
        let colmap = try ToolRunner.colmap()
        let colmapIdentity = try await ToolIdentity.colmap(colmap)

        // One folder per camera, so `single_camera_per_folder` gives each its own intrinsics.
        let images = output.appending(path: Self.imagesDirectory)
        let emptyFeatures = output.appending(path: "empty-features")
        var names: [String] = []  // As COLMAP names images: folder and file.
        for frame in frames {
            let image = input.appending(path: BlurStep.imagesDirectory).appending(path: frame.name)
            let camera = try Self.cameraFolder(of: frame, image: image)
            for folder in [images, emptyFeatures] {
                try FileManager.default.createDirectory(at: folder.appending(path: camera), withIntermediateDirectories: true)
            }
            let name = "\(camera)/\(frame.name)"
            try FileManager.default.copyItem(at: image, to: images.appending(path: name))
            try Data("0 128\n".utf8).write(to: emptyFeatures.appending(path: "\(name).txt"))
            names.append(name)
        }
        let database = output.appending(path: "database.db").path(percentEncoded: false)
        let sparse = output.appending(path: Self.sparseDirectory)
        let logs = output.appending(path: "logs")
        try FileManager.default.createDirectory(at: sparse, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)

        @Sendable func colmapRun(_ command: String, _ arguments: [String]) async throws {
            try await ToolRunner.run(
                colmap, arguments: [command, "--log_color", "0"] + arguments,
                log: logs.appending(path: "\(command).log"), gracePeriod: Self.colmapGracePeriod
            ) { line in
                if let (stage, fraction) = Self.progress(in: line, images: frames.count) {
                    progress(stage, fraction: fraction)
                }
            }
        }

        progress("Extracting features", fraction: 0)
        // COLMAP makes the rows of cameras and images, with no features, while the GPU extracts them.
        async let imported: Void = colmapRun("feature_importer", [
            "--database_path", database, "--image_path", images.path(percentEncoded: false),
            "--import_path", emptyFeatures.path(percentEncoded: false),
            "--ImageReader.single_camera_per_folder", "1", "--ImageReader.camera_model", "SIMPLE_RADIAL",
        ])
        var features: [(name: String, features: SIFTExtractor.Features)] = []
        try await SIFTExtractor().extract(
            count: names.count, load: { [names] in try .init(contentsOf: images.appending(path: names[$0])) }
        ) { index, extracted in
            features.append((names[index], extracted))
            progress("Extracting features", fraction: Double(features.count) / Double(names.count))
        }
        try await imported
        try ColmapDatabase(at: URL(filePath: database)).writeFeatures(features)
        features = []
        try FileManager.default.removeItem(at: emptyFeatures)
        // Matched and verified on the GPU (`GPUMatcher`, `GeometricVerifier`): COLMAP does it only with
        // CUDA. Its CPU brute force took 18 of the 20 minutes of a sequential run on 301 images (train),
        // and its verifier 4 minutes on 1000 video frames.
        progress("Matching features", fraction: 0)
        do {  // The connection closes before COLMAP opens the database again.
            let store = try ColmapDatabase(at: URL(filePath: database))
            let descriptors = try store.descriptors()
            let report = { (fraction: Double) in progress("Matching features", fraction: fraction) }
            let sequential = { Self.sequentialPartners(names: descriptors.map(\.name), overlap: parameters.overlap) }
            let pairs = switch Self.pairing(parameters.matcher, for: frames) {
            case .sequential:
                try GPUMatcher().match(descriptors, partners: sequential(), progress: report)
            case .sequentialAndLoops:
                try GPUMatcher().match(
                    descriptors,
                    partners: Self.joinedPartners(
                        sequential(),
                        loops: try Self.loopPairs(descriptors, scales: store.keypointScales()) {
                            progress("Finding loop pairs", fraction: $0)
                        }),
                    progress: report)
            case .exhaustive:
                try GPUMatcher().matchExhaustive(descriptors, progress: report)
            }
            try store.writeMatches(pairs.map { ($0.a, $0.b, $0.matches) })
            progress("Verifying matches", fraction: 0)
            try store.writeGeometries(GeometricVerifier().verify(pairs, views: store.views()) {
                progress("Verifying matches", fraction: $0)
            })
        }
        progress("Mapping", fraction: 0)
        try await colmapRun("mapper", [
            "--database_path", database, "--image_path", images.path(percentEncoded: false),
            "--output_path", sparse.path(percentEncoded: false),
        ] + Self.mapperOptions)

        var models: [SfMReport.Model] = []
        // One numbered folder per model.
        for directory in try FileManager.default.contentsOfDirectory(
            at: sparse, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
        where try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            let model = try ColmapModel.read(from: directory)
            models.append(.init(
                path: "\(Self.sparseDirectory)/\(directory.lastPathComponent)", registeredImages: model.images.count,
                points: model.points.count, meanReprojectionError: model.meanReprojectionError))
        }
        guard !models.isEmpty else { throw SfMError.noModel }
        models.sort { ($0.registeredImages, $1.path) > ($1.registeredImages, $0.path) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(SfMReport(images: frames.count, models: models, colmap: colmapIdentity))
            .write(to: output.appending(path: SfMReport.fileName))
    }

    /// Progress from a line of COLMAP 4.2.1's log, e.g. `Registering image #99 (num_reg_frames=87)`. `images` is the
    /// number of images given to COLMAP: the mapper's lines carry no total.
    static func progress(in line: String, images: Int) -> (stage: String, fraction: Double?)? {
        // "Registering image #99 (num_reg_frames=87)"; it restarts low if a model is discarded.
        if images > 0, let match = line.firstMatch(of: /Registering image #\d+ \(num_reg_frames=(\d+)\)/),
           let registered = Double(match.1) {
            return ("Mapping", min(registered / Double(images), 1))
        }
        return nil
    }
}
