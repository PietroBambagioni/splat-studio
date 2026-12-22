import Foundation
import Synchronization

public enum BrushError: Error, Equatable, LocalizedError {
    case invalidParameters
    /// Brush exited normally without exporting its last step: brush-cli d43bd1e also exits 0
    /// when training panics.
    case missingLastExport(step: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidParameters:
            "Training needs at least one step, an export interval and a refine interval of at least one step, SH degree 0-3, and test views every 2 or more images."
        case .missingLastExport(let step):
            "Brush stopped before exporting step \(step), the last one. Its log, train.log, is in the run folder."
        }
    }
}

/// Training with brush-cli (Brush `main` d43bd1e). It draws its progress only on a terminal, so
/// it runs under a pseudo-terminal (see `DECISIONS.md`).
public enum Brush {
    public struct Parameters: Codable, Equatable, Sendable {
        public var iterations = 30_000
        public var shDegree = 3
        public var seed = 42
        /// A PLY snapshot every this many steps (the live preview); the last step is always exported.
        public var exportEvery = 1_000
        /// Every nth image is held out and scored after the last step; nil trains on all images.
        public var evalSplitEvery: Int?
        /// Steps between refinements, where Brush grows and prunes splats; nil keeps Brush's default,
        /// 200. Brush advises about the number of images it takes to cover the scene (see `DECISIONS.md`).
        public var refineEvery: Int?

        public init() {}
    }

    /// Mean scores over the held-out images.
    public struct Evaluation: Codable, Equatable, Sendable {
        public var iteration: Int
        public var psnr: Double
        public var ssim: Double
    }

    public static let logName = "train.log"

    static func arguments(dataset: URL, output: URL, parameters: Parameters) throws -> [String] {
        guard parameters.iterations > 0, parameters.exportEvery > 0, (0...3).contains(parameters.shDegree),
              (parameters.evalSplitEvery ?? 2) >= 2, (parameters.refineEvery ?? 1) >= 1
        else { throw BrushError.invalidParameters }
        var arguments = [
            dataset.path(percentEncoded: false),
            "--total-train-iters", String(parameters.iterations), "--sh-degree", String(parameters.shDegree),
            "--seed", String(parameters.seed), "--export-every", String(parameters.exportEvery),
            "--export-path", output.path(percentEncoded: false),
        ]
        if let every = parameters.evalSplitEvery {
            arguments += ["--eval-every", String(parameters.iterations), "--eval-split-every", String(every)]
        }
        if let every = parameters.refineEvery {
            arguments += ["--refine-every", String(every)]
        }
        return arguments
    }

    /// Progress from one line of brush-cli's terminal output: the step counter of its progress bar
    /// ("1234/30000 Steps") or the dataset loading log line.
    static func progress(in line: String) -> (stage: String, fraction: Double?)? {
        if let match = line.firstMatch(of: /(\d+)\/(\d+) +Steps/),
           let done = Double(match.1), let total = Double(match.2), total > 0 {
            return ("Training", done / total)
        }
        if line.hasSuffix("] Loading dataset") { return ("Loading dataset", nil) }
        return nil
    }

    /// The scores in a log line or spinner message: "Eval iter 30000: PSNR 26.06, ssim 0.89".
    static func evaluation(in line: String) -> Evaluation? {
        guard let match = line.firstMatch(of: /Eval iter (\d+): PSNR ([0-9.]+), ssim ([0-9.]+)/),
              let iteration = Int(match.1), let psnr = Double(match.2), let ssim = Double(match.3)
        else { return nil }
        return Evaluation(iteration: iteration, psnr: psnr, ssim: ssim)
    }

    /// Trains on `dataset` (a COLMAP dataset as `UndistortStep` writes it), writing
    /// `export_<step>.ply` snapshots and `train.log` into `output`, which must exist. Returns the
    /// evaluations, one per evaluated step, if `evalSplitEvery` is set. Brush always exports the
    /// last step, so a run that exits without it has stopped early: brush-cli d43bd1e exits 0 when
    /// training panics (fixed upstream after it, see `DECISIONS.md`).
    static func train(
        executable: URL, dataset: URL, output: URL, parameters: Parameters, progress: StepReporter
    ) async throws -> [Evaluation] {
        let arguments = try arguments(dataset: dataset, output: output, parameters: parameters)
        // The eval spinner repeats its message on every redraw: keep one result per step.
        let evaluations = Mutex<[Int: Evaluation]>([:])
        progress("Loading dataset")
        try await ToolRunner.run(
            executable, arguments: arguments, log: output.appending(path: logName), terminal: true,
            environment: ["RUST_LOG": "info"]
        ) { line in
            if let evaluation = evaluation(in: line) {
                evaluations.withLock { $0[evaluation.iteration] = evaluation }
            }
            if let (stage, fraction) = Self.progress(in: line) { progress(stage, fraction: fraction) }
        }
        guard try TrainingRun.exports(in: output).contains(where: { $0.step == parameters.iterations }) else {
            throw BrushError.missingLastExport(step: parameters.iterations)
        }
        progress("Training", fraction: 1)
        return evaluations.withLock { $0.values.sorted { $0.iteration < $1.iteration } }
    }
}
