import Foundation

/// Result of the blur step, written to `blur/scores.json`.
public struct BlurReport: Codable, Equatable, Sendable {
    public static let fileName = "scores.json"

    public enum Reason: String, Codable, Sendable {
        /// The sharpest candidate of its group.
        case sharpest
        /// Another candidate of its group is sharper.
        case sharperInGroup
        /// Photos are always kept.
        case photo
        case keptByUser
        case droppedByUser
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var name: String
        /// Variance of the Laplacian; higher is sharper.
        public var score: Double
        public var selected: Bool
        public var reason: Reason
    }

    public var entries: [Entry]
}

public enum BlurError: Error, Equatable {
    case missingFrameIndex
    /// Overrides name frames that do not exist, e.g. after the frames were extracted again.
    case unknownFrames([String])
    case noFramesSelected
}

/// Scores every frame's sharpness and keeps the sharpest candidate of each group, so coverage
/// stays uniform along the video. Dropping a low percentile instead could remove a whole stretch
/// filmed while moving fast, which is where SfM then breaks. Manual overrides win.
///
/// Output: `scores.json` and `images/` with the selected frames (APFS clones, no extra space),
/// the input of SfM.
public struct BlurStep: PipelineStep {
    public enum Decision: String, Codable, Sendable {
        case keep
        case drop
    }

    public struct Parameters: Codable, Equatable, Sendable {
        /// Decisions from the frame grid, by frame name. They refer to the current frames: the
        /// app clears them when the frames step runs again with different parameters.
        public var overrides: [String: Decision]

        public init(overrides: [String: Decision] = [:]) {
            self.overrides = overrides
        }
    }

    public static let imagesDirectory = "images"
    /// Frames are scored at this width, so scores do not depend on the output resolution.
    static let scoringWidth = 1024

    public let id = StepID.blur
    public let version = 1
    public var parameters: Parameters

    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    @concurrent public func run(input: URL, output: URL) async throws {
        let indexURL = input.appending(path: FrameIndex.fileName)
        guard FileManager.default.fileExists(atPath: indexURL.path(percentEncoded: false)) else {
            throw BlurError.missingFrameIndex
        }
        let frames = try JSONDecoder().decode(FrameIndex.self, from: Data(contentsOf: indexURL)).frames
        let unknown = Set(parameters.overrides.keys).subtracting(frames.map(\.name))
        guard unknown.isEmpty else { throw BlurError.unknownFrames(unknown.sorted()) }

        let scores = try await score(frames.map { input.appending(path: $0.name) })
        var sharpest: [Int: Int] = [:]  // group -> index of its sharpest frame (first on ties)
        for (index, frame) in frames.enumerated() {
            guard let group = frame.group else { continue }
            if let best = sharpest[group], scores[best] >= scores[index] { continue }
            sharpest[group] = index
        }

        let entries = frames.enumerated().map { index, frame -> BlurReport.Entry in
            let reason: BlurReport.Reason = switch (parameters.overrides[frame.name], frame.group) {
            case (.keep?, _): .keptByUser
            case (.drop?, _): .droppedByUser
            case (nil, nil): .photo
            case (nil, let group?): sharpest[group] == index ? .sharpest : .sharperInGroup
            }
            let selected = [.sharpest, .photo, .keptByUser].contains(reason)
            return .init(name: frame.name, score: scores[index], selected: selected, reason: reason)
        }
        guard entries.contains(where: \.selected) else { throw BlurError.noFramesSelected }

        let images = output.appending(path: Self.imagesDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: false)
        for entry in entries where entry.selected {
            try FileManager.default.copyItem(at: input.appending(path: entry.name), to: images.appending(path: entry.name))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(BlurReport(entries: entries)).write(to: output.appending(path: BlurReport.fileName))
    }

    /// Scores in parallel, at most one image per core at a time.
    private func score(_ urls: [URL]) async throws -> [Double] {
        try await withThrowingTaskGroup(of: (Int, Double).self) { group in
            var scores = [Double](repeating: 0, count: urls.count)
            var next = 0
            func addTask() {
                let index = next
                group.addTask { (index, try Imaging.laplacianVariance(of: urls[index], width: Self.scoringWidth)) }
                next += 1
            }
            for _ in 0..<min(ProcessInfo.processInfo.activeProcessorCount, urls.count) { addTask() }
            while let (index, score) = try await group.next() {
                scores[index] = score
                if next < urls.count { addTask() }
            }
            return scores
        }
    }
}
