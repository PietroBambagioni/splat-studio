import Foundation
import Synchronization

extension Trainer {
    /// Trains on `dataset` (a COLMAP dataset as `UndistortStep` writes it), writing
    /// `export_<step>.ply` snapshots and `train.log` into `output`, which must exist. Returns the
    /// evaluations, one per evaluated step, if `evalSplitEvery` is set. A trainer always exports the
    /// last step, so a run that exits without it has stopped early: brush-cli d43bd1e exits 0 when
    /// training panics (fixed upstream after it, see `DECISIONS.md`).
    static func run(
        executable: URL, dataset: URL, output: URL, parameters: TrainingParameters, progress: StepReporter
    ) async throws -> [Brush.Evaluation] {
        let arguments = try parameters.arguments(dataset: dataset, output: output)
        // Brush's eval spinner repeats its message on every redraw: keep one result per step.
        let evaluations = Mutex<[Int: Brush.Evaluation]>([:])
        progress("Loading dataset")
        try await ToolRunner.run(
            executable, arguments: arguments, log: output.appending(path: Brush.logName), terminal: true,
            environment: ["RUST_LOG": "info"]
        ) { line in
            if let evaluation = Brush.evaluation(in: line) {
                evaluations.withLock { $0[evaluation.iteration] = evaluation }
            }
            if let (stage, fraction) = Brush.progress(in: line) { progress(stage, fraction: fraction) }
        }
        guard try TrainingRun.exports(in: output).contains(where: { $0.step == parameters.iterations }) else {
            throw TrainingError.missingLastExport(step: parameters.iterations)
        }
        progress("Training", fraction: 1)
        return evaluations.withLock { $0.values.sorted { $0.iteration < $1.iteration } }
    }
}
