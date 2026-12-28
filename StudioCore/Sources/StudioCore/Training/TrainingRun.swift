import Foundation

public enum TrainingError: Error, Equatable, LocalizedError {
    case noDataset
    case invalidParameters
    /// The trainer exited normally without exporting its last step: brush-cli d43bd1e also exits 0
    /// when training panics.
    case missingLastExport(step: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidParameters:
            "Training needs at least one step, an export interval and a refine interval of at least one step, SH degree 0-3, and test views every 2 or more images."
        case .missingLastExport(let step):
            "The trainer stopped before exporting step \(step), the last one. Its log, train.log, is in the run folder."
        case .noDataset: "The project has no dataset yet: run the pipeline through undistortion first."
        }
    }
}

/// A training run: `runs/<yyyyMMdd-HHmmss>/run.json`, next to the run's `train.log` and
/// `export_<step>.ply` snapshots. Runs live outside the step chain: training never changes
/// `project.json` (see `DECISIONS.md`).
public struct TrainingRun: Codable, Equatable, Sendable {
    public static let directory = "runs"
    public static let fileName = "run.json"

    public enum Status: String, Codable, Sendable {
        case running
        case done
        case failed
    }

    public var status: Status
    public var startedAt: Date
    public var finishedAt: Date?
    public var error: String?
    /// SHA-256 of the trainer's executable. brush-cli reports only its crate version, the same
    /// across commits, so the hash identifies the build.
    public var trainerSHA256: String
    public var parameters: TrainingParameters
    /// `ProjectStore.datasetFingerprint()` when the run started. If the current value differs,
    /// the run was trained on an older dataset.
    public var dataset: String
    public var evaluations: [Brush.Evaluation]

    /// The `export_<step>.ply` snapshots in a run folder, by step. Brush pads the step with zeros
    /// to the width of the step count.
    public static func exports(in folder: URL) throws -> [(step: Int, url: URL)] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .compactMap { name -> (step: Int, url: URL)? in
                guard let match = name.wholeMatch(of: /export_(\d+)\.ply/), let step = Int(match.1) else { return nil }
                return (step, folder.appending(path: name))
            }
            .sorted { $0.step < $1.step }
    }

    /// Exports kept once a newer one exists: every this many steps. The last is always kept.
    static let keptExportInterval = 5_000

    /// Deletes the exports that `newest` newer ones superseded, except every `keptExportInterval` steps.
    /// Brush exports often for the live preview; the run folder keeps what it kept before (see
    /// `DECISIONS.md`). An export another pass deleted first is skipped.
    static func pruneExports(in folder: URL, keeping newest: Int = 1) throws {
        for export in try exports(in: folder).dropLast(newest) where export.step % keptExportInterval != 0 {
            do {
                try FileManager.default.removeItem(at: export.url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            }
        }
    }

    /// Deletes the newest export if its trainer was stopped while writing it: Brush writes in place.
    static func deleteHalfWrittenExport(in folder: URL) throws {
        guard let newest = try exports(in: folder).last else { return }
        let data = try Data(contentsOf: newest.url, options: .alwaysMapped)
        if PLYHeader(data)?.fileSize != data.count { try FileManager.default.removeItem(at: newest.url) }
    }
}

extension ProjectStore {
    private static let modelFiles = ["cameras.bin", "images.bin", "points3D.bin"]

    /// Fingerprint of the sparse model in `dataset/sparse/0`, or nil when there is none. Taken
    /// from the files rather than the step record: COLMAP can give other poses for the same inputs.
    public nonisolated func datasetFingerprint() throws -> String? {
        let model = root.appending(path: StepID.undistort.directoryName).appending(path: "sparse/0")
        let files = Self.modelFiles.map { model.appending(path: $0) }
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) else {
            return nil
        }
        return try Fingerprint.of(files.map { try Fingerprint.ofFile(at: $0) })
    }

    /// The images in the sparse model of a dataset: `images.bin` starts with their number.
    static func photoCount(of dataset: URL) throws -> Int {
        let file = try FileHandle(forReadingFrom: dataset.appending(path: "sparse/0/images.bin"))
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 8) ?? Data()
        guard bytes.count == 8 else { throw CocoaError(.fileReadCorruptFile) }
        return Int(clamping: bytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) })
    }

    /// The runs in `runs/`, newest first. Folders without a readable `run.json` are skipped.
    public nonisolated func runs() throws -> [(folder: URL, run: TrainingRun)] {
        try Self.runs(in: root)
    }

    /// Runs a trainer on `dataset/` in a new run folder and returns the folder. A failed or
    /// cancelled run keeps its folder, with the error in `run.json`. The pipeline cannot run
    /// meanwhile (`pipelineBusy`), so `dataset/` does not change under the trainer.
    @discardableResult
    public func train(
        executable: URL, parameters: TrainingParameters, progress: StepReporter = .ignored
    ) async throws -> URL {
        let dataset = root.appending(path: StepID.undistort.directoryName)
        guard manifest.steps[.undistort]?.status == .done, let fingerprint = try datasetFingerprint() else {
            throw TrainingError.noDataset
        }
        let parameters = parameters.planned(photos: try Self.photoCount(of: dataset))
        _ = try parameters.arguments(dataset: dataset, output: dataset)  // Validates.
        guard !isRunning else { throw ProjectError.pipelineBusy }
        isRunning = true
        defer { isRunning = false }

        var run = TrainingRun(
            status: .running, startedAt: Date(), trainerSHA256: try Fingerprint.ofFile(at: executable),
            parameters: parameters, dataset: fingerprint, evaluations: [])
        let folder = try Self.makeRunFolder(in: root.appending(path: TrainingRun.directory), startedAt: run.startedAt)
        try Self.save(run, in: folder)
        // Superseded exports go while Brush trains, all but the last two, as the newest may be half
        // written, and once more at the end whatever the outcome. A failed deletion leaves a file
        // behind, nothing worse.
        let pruning = Task.detached(priority: .utility) {
            // Cancellation ends the sleep with an error, and the loop with it: the final pass
            // below is the last one.
            while (try? await Task.sleep(for: .seconds(10))) != nil {
                try? TrainingRun.pruneExports(in: folder, keeping: 2)
            }
        }
        defer {
            pruning.cancel()
            try? TrainingRun.pruneExports(in: folder)
        }
        do {
            run.evaluations = try await Trainer.run(
                executable: executable, dataset: dataset, output: folder, parameters: parameters, progress: progress)
        } catch {
            try? TrainingRun.deleteHalfWrittenExport(in: folder)
            run.status = .failed
            run.finishedAt = Date()
            run.error = error is CancellationError
                ? "cancelled" : (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            try? Self.save(run, in: folder)
            throw error
        }
        run.status = .done
        run.finishedAt = Date()
        try Self.save(run, in: folder)
        return folder
    }

    /// Runs left `running` by a crash or force quit become `failed`.
    static func failInterruptedRuns(in root: URL) throws {
        for (folder, var run) in try runs(in: root) where run.status == .running {
            run.status = .failed
            run.error = "interrupted"
            try save(run, in: folder)
        }
    }

    private static func runs(in root: URL) throws -> [(folder: URL, run: TrainingRun)] {
        let directory = root.appending(path: TrainingRun.directory)
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return [] }
        let runs = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
            .compactMap { name -> (folder: URL, run: TrainingRun)? in
                let folder = directory.appending(path: name)
                guard let data = try? Data(contentsOf: folder.appending(path: TrainingRun.fileName)),
                      let run = try? decoder().decode(TrainingRun.self, from: data)
                else { return nil }
                return (folder, run)
            }
        return runs.sorted {
            ($0.run.startedAt, $0.folder.lastPathComponent) > ($1.run.startedAt, $1.folder.lastPathComponent)
        }
    }

    private static func makeRunFolder(in directory: URL, startedAt: Date) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = try claimName(for: startedAt) {
            try FileManager.default.createDirectory(at: directory.appending(path: $0), withIntermediateDirectories: false)
        }
        return directory.appending(path: name)
    }

    private static func save(_ run: TrainingRun, in folder: URL) throws {
        try encoder().encode(run).write(to: folder.appending(path: TrainingRun.fileName), options: .atomic)
    }
}
