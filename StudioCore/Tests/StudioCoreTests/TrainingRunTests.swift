import Foundation
import Testing
@testable import StudioCore

/// A shell script standing in for brush-cli: prints two steps and an evaluation, writes
/// `export_2.ply` into the export path, then runs `ending`.
private func fakeBrush(in folder: URL, ending: String = "exit 0") throws -> URL {
    let url = folder.appending(path: "brush-cli")
    try write("""
        #!/bin/sh
        previous=""
        for argument in "$@"; do
            if [ "$previous" = "--export-path" ]; then export_path="$argument"; fi
            previous="$argument"
        done
        echo "1/2 Steps"
        echo "2/2 Steps"
        echo "Eval iter 2: PSNR 30.5, ssim 0.91"
        : > "$export_path/export_2.ply"
        \(ending)
        """, to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
    return url
}

/// A project whose pipeline ran with fake steps, plus a sparse model in `dataset/sparse/0`.
private func projectWithDataset(_ sandbox: borrowing Sandbox) async throws -> ProjectStore {
    let store = try await sandbox.makeProject()
    try await store.run(pipeline(RunLog()))
    let model = sandbox.projectRoot.appending(path: "dataset/sparse/0")
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    for name in ["cameras.bin", "images.bin", "points3D.bin"] {
        try write(name, to: model.appending(path: name))
    }
    return store
}

private func parameters() -> Brush.Parameters {
    var parameters = Brush.Parameters()
    parameters.iterations = 2
    parameters.exportEvery = 1
    parameters.evalSplitEvery = 8
    return parameters
}

struct TrainingRunTests {
    @Test func trainingRecordsARun() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder)
        let manifest = await store.manifest

        let folder = try await store.train(executable: brush, parameters: parameters())

        #expect(folder.deletingLastPathComponent().lastPathComponent == TrainingRun.directory)
        #expect(folder.lastPathComponent.wholeMatch(of: /\d{8}-\d{6}/) != nil)
        let runs = try store.runs()
        #expect(runs.map(\.folder) == [folder])
        let run = try #require(runs.first?.run)
        #expect(run.status == .done)
        #expect(run.finishedAt != nil && run.error == nil)
        #expect(run.parameters == parameters())
        #expect(run.trainerSHA256 == (try Fingerprint.ofFile(at: brush)))
        #expect(run.dataset == (try store.datasetFingerprint()))
        #expect(run.evaluations == [Brush.Evaluation(iteration: 2, psnr: 30.5, ssim: 0.91)])
        for name in [TrainingRun.fileName, Brush.logName, "export_2.ply"] {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false)))
        }
        #expect(await store.manifest == manifest)
    }

    @Test func runsAreListedNewestFirstWithDistinctFolders() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder)

        let first = try await store.train(executable: brush, parameters: parameters())
        let second = try await store.train(executable: brush, parameters: parameters())

        #expect(first != second)
        #expect(try store.runs().map(\.folder) == [second, first])
    }

    @Test func failedRunIsKeptWithItsError() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder, ending: "exit 3")

        await #expect(throws: (any Error).self) {
            try await store.train(executable: brush, parameters: parameters())
        }

        let run = try #require(try store.runs().first?.run)
        #expect(run.status == .failed)
        #expect(run.finishedAt != nil)
        #expect(run.error?.isEmpty == false)
    }

    @Test func trainingNeedsADataset() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let brush = try fakeBrush(in: sandbox.folder)

        await #expect(throws: TrainingError.noDataset) {
            try await store.train(executable: brush, parameters: parameters())
        }
        #expect(try store.runs().isEmpty)
        #expect(try store.datasetFingerprint() == nil)
    }

    @Test func invalidParametersLeaveNoRun() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        var invalid = parameters()
        invalid.iterations = 0

        await #expect(throws: BrushError.invalidParameters) {
            try await store.train(executable: try fakeBrush(in: sandbox.folder), parameters: invalid)
        }
        #expect(try store.runs().isEmpty)
    }

    @Test func pipelineWaitsForTrainingAndCancelFailsTheRun() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder, ending: "exec sleep 30")

        let training = Task { try await store.train(executable: brush, parameters: parameters()) }
        while try store.runs().first?.run.status != .running { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: ProjectError.pipelineBusy) { try await store.run(pipeline(RunLog())) }

        training.cancel()
        await #expect(throws: CancellationError.self) { try await training.value }
        let run = try #require(try store.runs().first?.run)
        #expect(run.status == .failed)
        #expect(run.error == "cancelled")
    }

    @Test func runsLeftRunningBecomeFailedOnOpen() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder)
        let folder = try await store.train(executable: brush, parameters: parameters())
        // As a crash would leave it.
        let url = folder.appending(path: TrainingRun.fileName)
        let edited = try read(url).replacing("\"status\" : \"done\"", with: "\"status\" : \"running\"")
        try write(edited, to: url)

        let reopened = try ProjectStore.open(at: sandbox.projectRoot)

        let run = try #require(try reopened.runs().first?.run)
        #expect(run.status == .failed)
        #expect(run.error == "interrupted")
    }

    @Test func datasetFingerprintFollowsTheModel() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let before = try #require(try store.datasetFingerprint())

        try write("other poses", to: sandbox.projectRoot.appending(path: "dataset/sparse/0/images.bin"))

        #expect(try store.datasetFingerprint() != before)
    }
}

/// M3 check: a run is reproducible from its saved config. Trains a project's dataset, then trains
/// it again with the parameters read back from the first run's `run.json`, and compares the two
/// runs. Writes both runs into the project's `runs/`, so give it a copy.
///
///     STUDIOCORE_BRUSH=/path/to/brush-cli STUDIOCORE_TRAIN_PROJECT=/path/to/project \
///         [STUDIOCORE_TRAIN_STEPS=7000] swift test -c release --filter RealTrainingReproCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_TRAIN_PROJECT"] != nil))
struct RealTrainingReproCheck {
    @Test func aRunIsReproducibleFromItsSavedConfig() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = URL(filePath: try #require(environment["STUDIOCORE_BRUSH"]))
        let store = try ProjectStore.open(at: URL(filePath: try #require(environment["STUDIOCORE_TRAIN_PROJECT"])))
        var parameters = Brush.Parameters()
        parameters.iterations = Int(environment["STUDIOCORE_TRAIN_STEPS"] ?? "") ?? 7_000
        parameters.evalSplitEvery = 8

        let firstFolder = try await store.train(executable: executable, parameters: parameters)
        let first = try ProjectStore.decoder().decode(
            TrainingRun.self, from: Data(contentsOf: firstFolder.appending(path: TrainingRun.fileName)))
        let secondFolder = try await store.train(executable: executable, parameters: first.parameters)
        let second = try #require(try store.runs().first { $0.folder == secondFolder }?.run)

        let finalPLY = "export_\(parameters.iterations).ply"
        let identical = try Data(contentsOf: firstFolder.appending(path: finalPLY))
            == Data(contentsOf: secondFolder.appending(path: finalPLY))
        print("repro: \(first.evaluations) vs \(second.evaluations); final PLYs identical: \(identical)")
        #expect(second.parameters == first.parameters)
        #expect(second.trainerSHA256 == first.trainerSHA256)
        #expect(second.dataset == first.dataset)
        let firstPSNR = try #require(first.evaluations.last).psnr
        let secondPSNR = try #require(second.evaluations.last).psnr
        // Seeds 42 and 7 differed by 0.025 dB on truck in M0.
        #expect(abs(firstPSNR - secondPSNR) <= 0.1)
    }
}
