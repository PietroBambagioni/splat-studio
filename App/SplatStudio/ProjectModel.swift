import Foundation
import StudioCore

/// UI state of an open project. `ProjectStore` owns the data on disk; this mirrors it after each
/// change and holds the edits not applied yet: the frame parameters and the manual overrides.
@Observable
final class ProjectModel {
    struct Cell: Identifiable {
        let frame: FrameIndex.Frame
        /// Selection with the pending overrides.
        let entry: BlurReport.Entry
        /// Score relative to the sharpest candidate of its group, 0-1; nil for photos. The raw
        /// Laplacian variance depends on content (a sharp white wall scores low), so only scores
        /// within a group compare.
        let relativeScore: Double?
        let isOverridden: Bool
        var id: String { frame.name }
    }

    /// A training run on disk.
    struct RunEntry: Identifiable {
        let folder: URL
        let run: TrainingRun
        /// Holds the splats of an archived run; nil when they are in the folder.
        let archive: URL?
        var id: URL { folder }
    }

    let store: ProjectStore
    let thumbnails = ThumbnailCache()
    var root: URL { store.root }

    private(set) var manifest: ProjectManifest
    private(set) var frames: [FrameIndex.Frame] = []
    /// Scores of the last blur run, aligned with `frames`; empty before it.
    private(set) var scores: [Double] = []
    var parameters: FramesStep.Parameters
    var overrides: [String: BlurStep.Decision]
    var sfmParameters: SfMStep.Parameters
    /// Diagnostics of the last SfM run.
    private(set) var sfmReport: SfMReport?
    /// What the running step is doing; nil when idle.
    private(set) var progress: StepProgress?
    private(set) var isImporting = false
    private(set) var runStartedAt: Date?
    private var runTask: Task<Void, Never>?
    /// Settings of the next training run. They start as those of the newest run, so a new run
    /// repeats it (seed included) unless changed; only the export interval is the current default.
    var trainingParameters = {
        var parameters = TrainingParameters()
        (parameters.trainer, parameters.quality) = (.instantGS, .high)
        return parameters
    }()
    /// Runs in `runs/`, newest first.
    private(set) var runs: [RunEntry] = []
    /// Fingerprint of the current dataset; runs with another one trained on an older dataset.
    private(set) var datasetFingerprint: String?
    /// What the trainer is doing; nil when no training runs.
    private(set) var trainingProgress: (stage: String, fraction: Double?)?
    private(set) var trainingStartedAt: Date?
    private var trainTask: Task<Void, Never>?
    /// Folder of the run that is being archived or restored.
    private(set) var archivingRun: URL?
    /// Created on first use: it sets up Metal.
    @ObservationIgnored lazy var preview = PreviewModel()
    /// Nil until the Editor tab first shows: it sets up a web view.
    @ObservationIgnored private var startedEditor: EditorModel?
    var editor: EditorModel {
        if let startedEditor { return startedEditor }
        let editor = EditorModel(store: store)
        startedEditor = editor
        return editor
    }
    var errorMessage: String?

    init(store: ProjectStore) async {
        self.store = store
        let manifest = await store.manifest
        self.manifest = manifest
        parameters = Self.decode(manifest.steps[.frames]?.parameters) ?? .init()
        overrides = (Self.decode(manifest.steps[.blur]?.parameters) as BlurStep.Parameters?)?.overrides ?? [:]
        sfmParameters = Self.decode(manifest.steps[.sfm]?.parameters) ?? .init()
        loadOutputs()
        if let newest = runs.first {
            trainingParameters = newest.run.parameters
            // How often a trainer exports is the live preview's cadence, not a training setting.
            trainingParameters.exportEvery = TrainingParameters().exportEvery
        }
    }

    var isRunning: Bool { runTask != nil }
    var isTraining: Bool { trainTask != nil }

    /// Progress of `step` while it runs.
    func progress(of step: StepID) -> StepProgress? {
        progress?.step == step && manifest.steps[step]?.status == .running ? progress : nil
    }
    var isBusy: Bool { isRunning || isImporting || isTraining }
    var hasDataset: Bool { doneRecord(.undistort) != nil }

    /// Runs without a trainer are from before there was a choice.
    var trainer: Trainer {
        get { trainingParameters.trainer ?? .brush }
        set {
            trainingParameters.trainer = newValue
            // Only Brush can train by a number of steps.
            if newValue == .instantGS, trainingParameters.quality == nil { trainingParameters.quality = .high }
        }
    }

    /// Nil: by a number of steps.
    var trainingQuality: TrainingQuality? {
        get { trainingParameters.quality }
        set {
            // The steps of a recipe say nothing to who chooses them by hand.
            if newValue == nil, trainingParameters.quality != nil { trainingParameters.iterations = TrainingParameters().iterations }
            trainingParameters.quality = newValue
        }
    }

    /// The trainer holds out every 8th image, as in the M0 trainer comparison, and scores them.
    var scoresHeldOutViews: Bool {
        get { trainingParameters.evalSplitEvery != nil }
        set { trainingParameters.evalSplitEvery = newValue ? 8 : nil }
    }

    /// Parameters of the last completed frames run.
    var appliedParameters: FramesStep.Parameters? { Self.decode(doneRecord(.frames)?.parameters) }
    var appliedOverrides: [String: BlurStep.Decision] {
        (Self.decode(doneRecord(.blur)?.parameters) as BlurStep.Parameters?)?.overrides ?? [:]
    }
    var hasPendingChanges: Bool { parameters != appliedParameters || overrides != appliedOverrides }
    /// The overrides the next run keeps. Frame names are reused when frames are extracted again, so with other
    /// parameters or videos they would fall on other frames.
    private var survivingOverrides: [String: BlurStep.Decision] {
        guard let appliedParameters, !overrides.isEmpty else { return overrides }
        guard appliedParameters == parameters else { return [:] }
        return BlurStep.overrides(overrides, madeOn: frames, survivingWith: manifest.sources)
    }
    var runClearsOverrides: Bool { survivingOverrides != overrides }

    func frameURL(_ name: String) -> URL {
        root.appending(path: StepID.frames.directoryName).appending(path: name)
    }

    /// Key for cached thumbnails: frame names repeat across runs of the frames step.
    func thumbnailKey(_ name: String) -> String {
        "\(manifest.steps[.frames]?.startedAt.timeIntervalSince1970 ?? 0)/\(name)"
    }

    var cells: [Cell] {
        guard !scores.isEmpty else { return [] }
        let entries = BlurStep.select(frames: frames, scores: scores, overrides: overrides)
        var best: [Int: Double] = [:]
        for (frame, score) in zip(frames, scores) {
            if let group = frame.group { best[group] = max(best[group] ?? 0, score) }
        }
        return zip(frames, entries).map { frame, entry in
            let relative = frame.group.flatMap { best[$0] }.map { $0 > 0 ? entry.score / $0 : 1 }
            return Cell(frame: frame, entry: entry, relativeScore: relative, isOverridden: overrides[frame.name] != nil)
        }
    }

    /// First click inverts the automatic decision, the second restores it.
    func toggle(_ name: String) {
        if overrides[name] != nil {
            overrides[name] = nil
        } else if let index = frames.firstIndex(where: { $0.name == name }), !scores.isEmpty {
            let automatic = BlurStep.select(frames: frames, scores: scores, overrides: [:])[index]
            overrides[name] = automatic.selected ? .drop : .keep
        }
    }

    func revert() {
        parameters = appliedParameters ?? .init()
        overrides = appliedOverrides
    }

    func importSources(_ urls: [URL]) async {
        guard !isBusy else { return }
        isImporting = true
        defer { isImporting = false }
        var refused: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try await store.importSource(at: url)
            } catch {
                refused.append(message(for: error))  // It names the file.
            }
        }
        if !refused.isEmpty {
            errorMessage = "Not imported (\(refused.count) of \(urls.count)):\n" + refused.prefix(5).joined(separator: "\n")
                + (refused.count > 5 ? "\n…" : "")
        }
        manifest = await store.manifest
    }

    /// Deletes a source's copy and its record.
    func removeSource(_ source: SourceFile) async {
        guard !isBusy else { return }
        do {
            try await store.removeSource(path: source.path)
        } catch {
            errorMessage = "Cannot remove \(URL(filePath: source.path).lastPathComponent): \(message(for: error))"
        }
        manifest = await store.manifest
    }

    /// Runs the pipeline up to `last`. Unchanged steps are skipped by their fingerprint, so
    /// applying new overrides reruns blur and whatever follows it.
    func run(through last: StepID) {
        guard !isBusy else { return }
        overrides = survivingOverrides
        let steps: [any PipelineStep] = [
            FramesStep(parameters: parameters), BlurStep(parameters: .init(overrides: overrides)),
            SfMStep(parameters: sfmParameters), UndistortStep(),
        ]
        let count = (StepID.allCases.firstIndex(of: last) ?? 0) + 1
        runStartedAt = .now
        runTask = Task {
            do {
                _ = try await store.run(Array(steps.prefix(count))) { progress in
                    Task { @MainActor in self.progress = progress }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = message(for: error)
            }
            manifest = await store.manifest
            loadOutputs()
            runTask = nil
            runStartedAt = nil
            progress = nil
        }
    }

    /// Runs the chosen trainer, bundled in the app, on the dataset in a new run folder.
    func train() {
        guard !isBusy else { return }
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: trainer.executableName) else {
            errorMessage = "\(trainer.executableName) is missing from the app bundle."
            return
        }
        let parameters = trainingParameters
        trainingStartedAt = .now
        trainTask = Task {
            do {
                try await store.train(executable: executable, parameters: parameters, progress: StepReporter { stage, fraction in
                    Task { @MainActor in
                        guard self.isTraining else { return }  // An update that arrives after the end.
                        // The run folder exists once the trainer reports: list it as running.
                        if self.trainingProgress == nil { self.loadRuns() }
                        self.trainingProgress = (stage, fraction)
                    }
                })
            } catch is CancellationError {
            } catch {
                errorMessage = message(for: error)
            }
            loadRuns()
            trainTask = nil
            trainingStartedAt = nil
            trainingProgress = nil
        }
    }

    /// Puts the last splats of a run into an archive in its folder and deletes the snapshots.
    func archive(_ entry: RunEntry) { changeArchive(of: entry) { try await TrainingRun.archive($0) } }

    /// Puts the splats of an archived run back into its folder.
    func restore(_ entry: RunEntry) { changeArchive(of: entry) { try await TrainingRun.restore($0) } }

    private func changeArchive(of entry: RunEntry, _ change: @escaping @Sendable (URL) async throws -> Void) {
        guard archivingRun == nil else { return }
        archivingRun = entry.folder
        Task {
            do {
                try await change(entry.folder)
            } catch {
                errorMessage = message(for: error)
            }
            archivingRun = nil
            loadRuns()
        }
    }

    /// Cancels the pipeline run or the training, whichever is running.
    func cancel() {
        runTask?.cancel()
        trainTask?.cancel()
    }

    /// Cancels as `cancel` does and returns once the tool has stopped.
    func stop() async {
        cancel()
        await runTask?.value
        await trainTask?.value
    }

    /// Whether closing the project would lose edits.
    func hasUnsavedEdits() async -> Bool { await startedEditor?.hasUnsavedEdits() ?? false }

    /// Picks up step status changes while a run is in progress, and the outputs of steps that
    /// just finished, so their results show before the whole run ends.
    func refreshManifest() async {
        let done = { (manifest: ProjectManifest) in Set(manifest.steps.filter { $0.value.status == .done }.keys) }
        let before = done(manifest)
        manifest = await store.manifest
        // Only when a step finished: a step that starts keeps the old outputs on screen.
        if !done(manifest).isSubset(of: before) { loadOutputs() }
    }

    private func doneRecord(_ step: StepID) -> StepRecord? {
        manifest.steps[step].flatMap { $0.status == .done ? $0 : nil }
    }

    private func loadOutputs() {
        frames = doneRecord(.frames).flatMap { _ in
            read(FrameIndex.self, at: root.appending(path: StepID.frames.directoryName).appending(path: FrameIndex.fileName))
        }?.frames ?? []
        let report = doneRecord(.blur).flatMap { _ in
            read(BlurReport.self, at: root.appending(path: StepID.blur.directoryName).appending(path: BlurReport.fileName))
        }
        scores = report.flatMap { $0.entries.map(\.name) == frames.map(\.name) ? $0.entries.map(\.score) : nil } ?? []
        sfmReport = doneRecord(.sfm).flatMap { _ in
            read(SfMReport.self, at: root.appending(path: StepID.sfm.directoryName).appending(path: SfMReport.fileName))
        }
        loadRuns()
    }

    /// Also takes the dataset fingerprint: undistortion may have replaced the dataset.
    private func loadRuns() {
        do {
            runs = try store.runs().map { RunEntry(folder: $0.folder, run: $0.run, archive: TrainingRun.archive(in: $0.folder)) }
            datasetFingerprint = try store.datasetFingerprint()
        } catch {
            errorMessage = "Cannot read the training runs: \(message(for: error))"
        }
    }

    private func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch {
            errorMessage = "Cannot read \(url.lastPathComponent): \(message(for: error))"
            return nil
        }
    }

    private static func decode<T: Decodable>(_ value: JSONValue?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
