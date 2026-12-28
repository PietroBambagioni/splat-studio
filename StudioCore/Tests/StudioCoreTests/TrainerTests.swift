import Foundation
import Synchronization
import Testing
@testable import StudioCore

struct TrainerTests {
    private let dataset = URL(filePath: "/data/set"), output = URL(filePath: "/runs/a")

    @Test func ourTrainerTakesMoreStepsForMorePhotos() throws {
        var parameters = TrainingParameters()
        parameters.trainer = .instantGS
        parameters.evalSplitEvery = 8
        for (quality, photos, longer) in [(TrainingQuality.fast, 225, 1), (.fast, 985, 2), (.high, 225, 3), (.high, 985, 5)] {
            parameters.quality = quality
            let planned = parameters.planned(photos: photos)
            #expect(planned.iterations == 1_600 * longer - 1)
            #expect(try planned.arguments(dataset: dataset, output: output) == [
                "/data/set", "/runs/a", "--standard", "--longer", "\(longer)", "--seed", "42",
                "--export-every", "\(160 * longer)", "--test-every", "8",
            ])
        }
        parameters.evalSplitEvery = nil
        #expect(try parameters.planned(photos: 225).arguments(dataset: dataset, output: output).suffix(2) == ["--test-every", "0"])
    }

    @Test func ourTrainerWithoutAQualityTrainsWell() {
        var parameters = TrainingParameters()
        parameters.trainer = .instantGS
        #expect(parameters.planned(photos: 225).quality == .high)
    }

    /// What `spike/brush/train.py --recipe standard` and `long` pass, plus the snapshots.
    @Test func brushTakesTheRecipeOfAQuality() throws {
        var parameters = TrainingParameters()
        parameters.trainer = .brush
        parameters.quality = .fast
        #expect(try parameters.planned(photos: 985).arguments(dataset: dataset, output: output) == [
            "/data/set", "--total-train-iters", "13000", "--sh-degree", "3", "--seed", "42", "--export-every", "1000",
            "--export-path", "/runs/a", "--refine-every", "333", "--growth-stop-iter", "8000", "--coarse-until-iter", "8000",
            "--sample-until-iter", "13000", "--average-from-iter", "11000", "--max-splats", "2000000", "--ssim-weight", "0.5",
            "--lr-factors", "0:3,13000:1.5", "--lr-coeffs-sh-scale", "3.3", "--lr-mean", "6e-5", "--lr-mean-end", "6e-7",
            "--match-exposures", "--fill-gaps",
        ])
        parameters.quality = .high
        let long = try parameters.planned(photos: 985).arguments(dataset: dataset, output: output)
        for (option, value) in [("--total-train-iters", "26000"), ("--refine-every", "667"), ("--growth-stop-iter", "16000"),
                                ("--average-from-iter", "22000"), ("--max-splats", "3000000"), ("--lr-factors", "0:3,26000:1.5")] {
            #expect(long.firstIndex(of: option).map { long[$0 + 1] } == value)
        }
    }

    /// The settings start as those of the newest run, and the app hides the SH degree of a quality.
    @Test func aQualityIgnoresTheSHDegreeOfARunBySteps() {
        var parameters = TrainingParameters()
        parameters.shDegree = 0
        for trainer in Trainer.allCases {
            (parameters.trainer, parameters.quality) = (trainer, .high)
            #expect(parameters.planned(photos: 225).shDegree == 3)
        }
        (parameters.trainer, parameters.quality) = (.brush, nil)
        #expect(parameters.planned(photos: 225).shDegree == 0)
    }

    @Test func runsSavedBeforeTheChoiceAreBrushByItsSteps() throws {
        let saved = #"{"exportEvery": 1000, "iterations": 7000, "refineEvery": 500, "seed": 42, "shDegree": 2}"#
        let parameters = try JSONDecoder().decode(TrainingParameters.self, from: Data(saved.utf8))
        #expect(parameters.trainer == nil && parameters.quality == nil)
        #expect(parameters.planned(photos: 985) == parameters)
        #expect(try parameters.arguments(dataset: dataset, output: output).contains("--refine-every"))
    }

    @Test func photosAreCountedFromTheModel() throws {
        let sandbox = try Sandbox()
        let model = sandbox.folder.appending(path: "sparse/0")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data([0xd9, 3, 0, 0, 0, 0, 0, 0, 1, 2, 3]).write(to: model.appending(path: "images.bin"))
        #expect(try ProjectStore.photoCount(of: sandbox.folder) == 985)
    }

    /// Lines of `igs` on a pseudo-terminal, as `ToolRunner` delivers them.
    @Test func ourTrainerPrintsWhatBrushDoes() throws {
        #expect(Brush.progress(in: "[igs] Loading dataset")?.stage == "Loading dataset")
        #expect(Brush.progress(in: "1230/4799 Steps")?.fraction == 1230.0 / 4799)
        #expect(Brush.evaluation(in: "Eval iter 4799: PSNR 37.7941, ssim 0.9710") == Brush.Evaluation(iteration: 4799, psnr: 37.7941, ssim: 0.971))
    }
}

/// Trains a dataset written by `UndistortStep` with each trainer of the app, fast, and scores it on the held-out photos;
/// then stops our own in the middle. 1 to 2 minutes for each trainer.
///
///     STUDIOCORE_TRAINERS=/path/to/SplatStudio.app/Contents/MacOS STUDIOCORE_TRAINERS_DATASET=/path/to/project/dataset \
///         swift test --filter RealTrainersCheck
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_TRAINERS"] != nil))
struct RealTrainersCheck {
    private func inputs() throws -> (folder: URL, dataset: URL) {
        let environment = ProcessInfo.processInfo.environment
        return (URL(filePath: try #require(environment["STUDIOCORE_TRAINERS"])), URL(filePath: try #require(environment["STUDIOCORE_TRAINERS_DATASET"])))
    }

    @Test(arguments: Trainer.allCases) func trainsExportsAndScores(trainer: Trainer) async throws {
        let (folder, dataset) = try inputs(), sandbox = try Sandbox()
        var parameters = TrainingParameters()
        (parameters.trainer, parameters.quality, parameters.evalSplitEvery) = (trainer, .fast, 8)
        parameters = parameters.planned(photos: try ProjectStore.photoCount(of: dataset))
        let fractions = Mutex<[Double]>([]), start = ContinuousClock.now
        let evaluations = try await Trainer.run(
            executable: folder.appending(path: trainer.executableName), dataset: dataset, output: sandbox.folder, parameters: parameters,
            progress: StepReporter { stage, fraction in if stage == "Training", let fraction { fractions.withLock { $0.append(fraction) } } })
        let seen = fractions.withLock { $0 }, exports = try TrainingRun.exports(in: sandbox.folder)
        print("\(trainer): \(ContinuousClock.now - start), \(evaluations), \(exports.count) exports, \(seen.count) progress updates")
        #expect(seen.count > 100 && seen == seen.sorted())
        #expect(exports.count >= 10 && exports.last?.step == parameters.iterations)
        #expect((evaluations.last?.psnr ?? 0) > 20 && evaluations.last?.iteration == parameters.iterations)
    }

    /// Quitting the app closes the terminal of our trainer: it must not go on, with the GPU and 10 GB, for nobody.
    /// (Brush does go on.)
    @Test func ourTrainerStopsWhenItsTerminalCloses() async throws {
        let (folder, dataset) = try inputs(), sandbox = try Sandbox()
        var parameters = TrainingParameters()
        (parameters.trainer, parameters.quality) = (.instantGS, .fast)
        parameters = parameters.planned(photos: try ProjectStore.photoCount(of: dataset))
        var primary: Int32 = -1, secondary: Int32 = -1
        try #require(openpty(&primary, &secondary, nil, nil, nil) == 0)
        let terminal = FileHandle(fileDescriptor: primary, closeOnDealloc: false), process = Process()
        process.executableURL = folder.appending(path: Trainer.instantGS.executableName)
        process.arguments = try parameters.arguments(dataset: dataset, output: sandbox.folder)
        (process.standardOutput, process.standardError) = (FileHandle(fileDescriptor: secondary), FileHandle(fileDescriptor: secondary))
        try process.run()
        close(secondary)
        defer { if process.isRunning { process.terminate() } }
        while try TrainingRun.exports(in: sandbox.folder).isEmpty {
            try #require(process.isRunning)
            _ = terminal.availableData
        }
        close(primary)
        for _ in 0..<50 where process.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!process.isRunning)
    }

    @Test func cancellingStopsOurTrainer() async throws {
        let (folder, dataset) = try inputs(), sandbox = try Sandbox(), training = Mutex(false)
        var parameters = TrainingParameters()
        parameters.trainer = .instantGS
        let planned = parameters.planned(photos: try ProjectStore.photoCount(of: dataset)), output = sandbox.folder
        let run = Task {
            try await Trainer.run(
                executable: folder.appending(path: Trainer.instantGS.executableName), dataset: dataset, output: output, parameters: planned,
                progress: StepReporter { stage, fraction in if stage == "Training", (fraction ?? 0) > 0 { training.withLock { $0 = true } } })
        }
        while !training.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(50)) }
        let cancelled = ContinuousClock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - cancelled < .seconds(2))
    }
}
