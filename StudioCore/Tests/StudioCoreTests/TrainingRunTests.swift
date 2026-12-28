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

private func parameters() -> TrainingParameters {
    var parameters = TrainingParameters()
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

    @Test func exportsAreListedByStep() throws {
        let sandbox = try Sandbox()
        let names = ["export_10000.ply", "export_05000.ply", "export_30000.ply", "export_x.ply", "export_5.ply.part",
                     Brush.logName, TrainingRun.fileName]
        for name in names { try write("", to: sandbox.folder.appending(path: name)) }

        let exports = try TrainingRun.exports(in: sandbox.folder)

        #expect(exports.map(\.step) == [5_000, 10_000, 30_000])
        #expect(exports.map(\.url.lastPathComponent) == ["export_05000.ply", "export_10000.ply", "export_30000.ply"])
    }

    @Test func supersededExportsArePrunedButEvery5000thAndTheLast() throws {
        let sandbox = try Sandbox()
        for step in stride(from: 1_000, through: 12_000, by: 1_000) {
            try write("", to: sandbox.folder.appending(path: "export_\(String(format: "%05d", step)).ply"))
        }

        try TrainingRun.pruneExports(in: sandbox.folder)

        #expect(try TrainingRun.exports(in: sandbox.folder).map(\.step) == [5_000, 10_000, 12_000])
    }

    @Test func concurrentPrunesLeaveTheSameExports() async throws {
        // When training ends, the pruning loop's last pass can overlap the final one.
        let sandbox = try Sandbox()
        for step in stride(from: 1_000, through: 400_000, by: 1_000) {
            try write("", to: sandbox.folder.appending(path: "export_\(String(format: "%06d", step)).ply"))
        }
        let folder = sandbox.folder
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try TrainingRun.pruneExports(in: folder) } }
            try await group.waitForAll()
        }
        #expect(try TrainingRun.exports(in: folder).map(\.step) == Array(stride(from: 5_000, through: 400_000, by: 5_000)))
    }

    @Test func trainingPrunesItsExports() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder, ending: """
            for step in 04000 05000 06000 07000; do : > "$export_path/export_$step.ply"; done
            exit 0
            """)

        let folder = try await store.train(executable: brush, parameters: parameters())

        #expect(try TrainingRun.exports(in: folder).map(\.step) == [5_000, 7_000])
    }

    /// Brush writes its exports in place: until the newest is whole, the one before it is the last good one.
    @Test func pruningCanKeepTheExportBeforeTheNewest() throws {
        let sandbox = try Sandbox()
        for step in ["01000", "02000", "03000"] { try write("", to: sandbox.folder.appending(path: "export_\(step).ply")) }
        try TrainingRun.pruneExports(in: sandbox.folder, keeping: 2)
        #expect(try TrainingRun.exports(in: sandbox.folder).map(\.step) == [2_000, 3_000])
    }

    @Test func aRunStoppedWhileExportingKeepsItsLastWholeExport() async throws {
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let header = #"ply\nformat binary_little_endian 1.0\nelement vertex 2\nproperty float x\nend_header\n"#
        let brush = try fakeBrush(in: sandbox.folder, ending: """
            printf '\(header)12345678' > "$export_path/export_04000.ply"
            printf '\(header)1234' > "$export_path/export_06000.ply"
            exit 3
            """)
        await #expect(throws: ToolError.self) { try await store.train(executable: brush, parameters: parameters()) }
        let folder = try #require(try store.runs().first?.folder)
        #expect(try TrainingRun.exports(in: folder).map(\.step) == [4_000])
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

    @Test func runEndingWithoutItsLastExportFails() async throws {
        // brush-cli d43bd1e exits 0 when training panics, after printing "Done training!".
        let sandbox = try Sandbox()
        let store = try await projectWithDataset(sandbox)
        let brush = try fakeBrush(in: sandbox.folder, ending: """
            rm "$export_path/export_2.ply"
            echo "Done training!"
            exit 0
            """)

        await #expect(throws: TrainingError.missingLastExport(step: 2)) {
            try await store.train(executable: brush, parameters: parameters())
        }

        let run = try #require(try store.runs().first?.run)
        #expect(run.status == .failed)
        #expect(run.error == TrainingError.missingLastExport(step: 2).errorDescription)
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

        await #expect(throws: TrainingError.invalidParameters) {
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
/// it twice more with the parameters read back from the first run's `run.json`, and compares the
/// three runs. Brush on Metal is not deterministic (the splats differ between identical runs), so
/// the scores must agree within noise (see `DECISIONS.md`, 2026-12-10). Writes the runs into the
/// project's `runs/`, so give it a copy. About 50 minutes on IMG_2006 at 30k steps.
///
///     STUDIOCORE_BRUSH=/path/to/brush-cli STUDIOCORE_TRAIN_PROJECT=/path/to/project \
///         [STUDIOCORE_TRAIN_STEPS=30000] swift test -c release --filter RealTrainingReproCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_TRAIN_PROJECT"] != nil))
struct RealTrainingReproCheck {
    @Test func aRunIsReproducibleFromItsSavedConfig() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = URL(filePath: try #require(environment["STUDIOCORE_BRUSH"]))
        let store = try ProjectStore.open(at: URL(filePath: try #require(environment["STUDIOCORE_TRAIN_PROJECT"])))
        var parameters = TrainingParameters()
        parameters.iterations = Int(environment["STUDIOCORE_TRAIN_STEPS"] ?? "") ?? parameters.iterations
        parameters.evalSplitEvery = 8

        let firstFolder = try await store.train(executable: executable, parameters: parameters)
        let saved = try ProjectStore.decoder().decode(
            TrainingRun.self, from: Data(contentsOf: firstFolder.appending(path: TrainingRun.fileName)))
        var folders = [firstFolder]
        for _ in 0..<2 {
            folders.append(try await store.train(executable: executable, parameters: saved.parameters))
        }
        let all = try store.runs()
        let runs = try folders.map { folder in try #require(all.first { $0.folder == folder }?.run) }

        let psnrs = try runs.map { try #require($0.evaluations.last).psnr }
        let spread = psnrs.max()! - psnrs.min()!
        print("repro: \(runs.map(\.evaluations)); PSNR spread \(spread) dB")
        for run in runs {
            #expect(run.parameters == saved.parameters)
            #expect(run.trainerSHA256 == saved.trainerSHA256)
            #expect(run.dataset == saved.dataset)
        }
        // Three 30k runs of IMG_2006 spread over 0.11 dB (standard deviation 0.06 dB).
        #expect(spread <= 0.25)
    }
}
