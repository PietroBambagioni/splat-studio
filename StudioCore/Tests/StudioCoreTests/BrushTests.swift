import Foundation
import Synchronization
import Testing
@testable import StudioCore

struct BrushTests {
    @Test func argumentsSpellOutEveryParameter() throws {
        var parameters = Brush.Parameters()
        parameters.iterations = 7000
        parameters.shDegree = 2
        parameters.seed = 7
        parameters.exportEvery = 1000
        parameters.evalSplitEvery = 8
        let arguments = try Brush.arguments(
            dataset: URL(filePath: "/data/set"), output: URL(filePath: "/runs/a"), parameters: parameters)
        #expect(arguments == [
            "/data/set", "--total-train-iters", "7000", "--sh-degree", "2", "--seed", "7",
            "--export-every", "1000", "--export-path", "/runs/a", "--eval-every", "7000",
            "--eval-split-every", "8",
        ])
        parameters.evalSplitEvery = nil
        let noEval = try Brush.arguments(
            dataset: URL(filePath: "/data/set"), output: URL(filePath: "/runs/a"), parameters: parameters)
        #expect(!noEval.contains("--eval-split-every"))
        #expect(!noEval.contains("--refine-every"))  // Brush's own default
        parameters.refineEvery = 1000
        let refined = try Brush.arguments(
            dataset: URL(filePath: "/data/set"), output: URL(filePath: "/runs/a"), parameters: parameters)
        #expect(refined.suffix(2) == ["--refine-every", "1000"])
    }

    @Test func runsSavedBeforeRefineEveryStillDecode() throws {
        let saved = #"{"exportEvery": 1000, "iterations": 30000, "seed": 42, "shDegree": 3}"#
        let parameters = try JSONDecoder().decode(Brush.Parameters.self, from: Data(saved.utf8))
        #expect(parameters.refineEvery == nil)
        #expect(parameters.iterations == 30000)
    }

    @Test func invalidParametersThrow() {
        let cases: [(inout Brush.Parameters) -> Void] = [
            { $0.iterations = 0 }, { $0.shDegree = 4 }, { $0.shDegree = -1 }, { $0.exportEvery = 0 },
            { $0.evalSplitEvery = 1 }, { $0.refineEvery = 0 },
        ]
        for change in cases {
            var parameters = Brush.Parameters()
            change(&parameters)
            #expect(throws: BrushError.invalidParameters) {
                try Brush.arguments(dataset: URL(filePath: "/d"), output: URL(filePath: "/o"), parameters: parameters)
            }
        }
    }

    @Test func progressFromTerminalLines() throws {
        // Lines as `ToolRunner` delivers them from brush-cli d43bd1e under a pseudo-terminal.
        let training = "[1m 23s] ◍◍◍◍◍○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○○    1234/30000   Steps (45/s, 10m remaining)     🖌️ Training"
        let parsed = try #require(Brush.progress(in: training))
        #expect(parsed.stage == "Training")
        #expect(parsed.fraction == 1234.0 / 30000)
        let loading = try #require(Brush.progress(in: "[2026-12-10T00:03:45Z INFO  brush_process::train_stream] Loading dataset"))
        #expect(loading.stage == "Loading dataset")
        #expect(loading.fraction == nil)
        #expect(Brush.progress(in: "[2026-12-10T00:03:45Z INFO  brush_cli] Refine iter 201, 72760 splats.") == nil)
        #expect(Brush.progress(in: "[0s] ○○○ 0/0 Steps") == nil)
    }

    @Test func evaluationFromLogLine() {
        #expect(Brush.evaluation(in: "[2026-12-10T03:00:00Z INFO  brush_cli] Eval iter 30000: PSNR 26.061234, ssim 0.8912")
            == Brush.Evaluation(iteration: 30000, psnr: 26.061234, ssim: 0.8912))
        #expect(Brush.evaluation(in: "✅ Eval iter 30000: PSNR 26.06, ssim 0.89") != nil)
        #expect(Brush.evaluation(in: "[2026-12-10T03:00:00Z INFO  brush_cli] Refine iter 201, 72760 splats.") == nil)
    }
}

/// Trains briefly with the real brush-cli on a dataset written by `UndistortStep`.
///
///     STUDIOCORE_BRUSH=/path/to/brush-cli STUDIOCORE_BRUSH_DATASET=/path/to/project/dataset \
///         swift test --filter RealBrushCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_BRUSH"] != nil))
struct RealBrushCheck {
    @Test func trainsExportsAndEvaluates() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = URL(filePath: try #require(environment["STUDIOCORE_BRUSH"]))
        let dataset = URL(filePath: try #require(environment["STUDIOCORE_BRUSH_DATASET"]))
        let sandbox = try Sandbox()
        var parameters = Brush.Parameters()
        parameters.iterations = 300
        parameters.exportEvery = 100
        parameters.evalSplitEvery = 8

        let fractions = Mutex<[Double]>([])
        let evaluations = try await Brush.train(
            executable: executable, dataset: dataset, output: sandbox.folder, parameters: parameters,
            progress: StepReporter { stage, fraction in
                if stage == "Training", let fraction { fractions.withLock { $0.append(fraction) } }
            })
        let seen = fractions.withLock { $0 }
        print("brush: \(seen.count) progress updates, last \(seen.last ?? -1); \(evaluations)")
        #expect(seen.count >= 5)
        #expect(seen == seen.sorted())
        #expect((seen.last ?? 0) >= 0.9)
        #expect(evaluations.count == 1)
        #expect(evaluations.first?.iteration == 300)
        #expect((evaluations.first?.psnr ?? 0) > 10)
        for step in [100, 200, 300] {
            #expect(FileManager.default.fileExists(atPath: sandbox.folder.appending(path: "export_\(step).ply").path(percentEncoded: false)))
        }
        let log = try String(contentsOf: sandbox.folder.appending(path: Brush.logName), encoding: .utf8)
        print("brush: log \(log.utf8.count) bytes, \(log.split(separator: "\n").count) lines")
        #expect(log.contains("Eval iter 300"))
    }
}

/// M3 check: training through `Brush.train` reproduces the M0 spike's score on truck. `PLAN.md`,
/// M0 table: Brush `main` d43bd1e, 30k steps, every 8th image held out, seed 42 scored 26.177 dB
/// (seed 7: 26.202) with `spike/scripts/eval_renders.py`, which averages per-image PSNR as Brush
/// does, on 8-bit renders. About 25 minutes on AC power.
///
///     STUDIOCORE_BRUSH=/path/to/brush-cli STUDIOCORE_BRUSH_TRUCK=/path/to/tandt/truck \
///         swift test -c release --filter RealBrushSpikeCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_BRUSH_TRUCK"] != nil))
struct RealBrushSpikeCheck {
    @Test func reproducesTheSpikeScoreOnTruck() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = URL(filePath: try #require(environment["STUDIOCORE_BRUSH"]))
        let dataset = URL(filePath: try #require(environment["STUDIOCORE_BRUSH_TRUCK"]))
        let sandbox = try Sandbox()
        var parameters = Brush.Parameters()
        parameters.evalSplitEvery = 8

        let clock = ContinuousClock()
        let start = clock.now
        let evaluations = try await Brush.train(
            executable: executable, dataset: dataset, output: sandbox.folder, parameters: parameters, progress: .ignored)
        print("brush truck: \(clock.now - start), \(evaluations)")
        let evaluation = try #require(evaluations.last)
        #expect(evaluation.iteration == 30_000)
        // Seeds 42 and 7 differed by 0.025 dB in M0; 0.1 dB allows for that and for rounding.
        #expect(abs(evaluation.psnr - 26.177) <= 0.1)
    }
}

extension RealBrushCheck {
    @Test func cancellingStopsTraining() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = URL(filePath: try #require(environment["STUDIOCORE_BRUSH"]))
        let dataset = URL(filePath: try #require(environment["STUDIOCORE_BRUSH_DATASET"]))
        let sandbox = try Sandbox()
        var parameters = Brush.Parameters()
        parameters.iterations = 30_000

        let training = Mutex(false)
        let run = Task {
            try await Brush.train(
                executable: executable, dataset: dataset, output: sandbox.folder, parameters: parameters,
                progress: StepReporter { stage, fraction in
                    if stage == "Training", (fraction ?? 0) > 0 { training.withLock { $0 = true } }
                })
        }
        while !training.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(50)) }
        let clock = ContinuousClock()
        let cancelled = clock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        print("brush: cancelled in \(clock.now - cancelled)")
        #expect(clock.now - cancelled < .seconds(2))
    }
}
