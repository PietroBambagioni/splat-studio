import Foundation

public enum UndistortError: Error, Equatable, LocalizedError {
    case missingSfMReport

    public var errorDescription: String? {
        "The SfM step's output has no report; run the SfM step again."
    }
}

/// Undistorts the largest SfM model to PINHOLE cameras with COLMAP's `image_undistorter`, the
/// input format of the trainer.
///
/// Output: `images/<source>/<frame>` (JPEG quality 100, COLMAP's default), `sparse/0/` and `logs/`. The
/// `stereo/` folder and scripts COLMAP adds for dense reconstruction are removed.
public struct UndistortStep: PipelineStep {
    public struct Parameters: Codable, Equatable, Sendable {
        public init() {}
    }

    public let id = StepID.undistort
    public let version = 1
    public let parameters = Parameters()

    public init() {}

    public func toolIdentity() async throws -> ToolIdentity? {
        try await .colmap(ToolRunner.locate("colmap"))
    }

    @concurrent public func run(input: URL, output: URL, progress: StepReporter) async throws {
        let reportURL = input.appending(path: SfMReport.fileName)
        guard FileManager.default.fileExists(atPath: reportURL.path(percentEncoded: false)) else {
            throw UndistortError.missingSfMReport
        }
        let report = try JSONDecoder().decode(SfMReport.self, from: Data(contentsOf: reportURL))
        guard let model = report.models.first else { throw SfMError.noModel }

        let logs = output.appending(path: "logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
        progress("Undistorting images", fraction: 0)
        try await ToolRunner.run(
            try ToolRunner.locate("colmap"),
            arguments: [
                "image_undistorter", "--log_color", "0",
                "--image_path", input.appending(path: SfMStep.imagesDirectory).path(percentEncoded: false),
                "--input_path", input.appending(path: model.path).path(percentEncoded: false),
                "--output_path", output.path(percentEncoded: false), "--output_type", "COLMAP",
            ],
            log: logs.appending(path: "image_undistorter.log"), gracePeriod: SfMStep.colmapGracePeriod
        ) { line in
            if let range = line.range(of: "Undistorting image "),
               let match = line[range.upperBound...].firstMatch(of: /\[(\d+)\/(\d+)\]/),
               let done = Double(match.1), let total = Double(match.2), total > 0 {
                progress("Undistorting images", fraction: done / total)
            }
        }

        // Trainers read the model from sparse/0.
        let sparse = output.appending(path: SfMStep.sparseDirectory)
        let model0 = sparse.appending(path: "0")
        try FileManager.default.createDirectory(at: model0, withIntermediateDirectories: false)
        for file in try FileManager.default.contentsOfDirectory(at: sparse, includingPropertiesForKeys: nil)
        where file.pathExtension == "bin" {
            try FileManager.default.moveItem(at: file, to: model0.appending(path: file.lastPathComponent))
        }
        for leftover in ["stereo", "run-colmap-geometric.sh", "run-colmap-photometric.sh"] {
            try? FileManager.default.removeItem(at: output.appending(path: leftover))
        }
    }
}
