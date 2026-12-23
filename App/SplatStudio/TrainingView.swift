import AppKit
import StudioCore
import SwiftUI

/// Settings of the next training run and the project's runs on the left, the preview of a run on
/// the right.
struct TrainingView: View {
    @Bindable var model: ProjectModel
    let openInEditor: (ProjectModel.RunEntry) -> Void
    /// The run in the preview. Nil follows the newest run, so a run shows while it trains.
    @State private var selection: URL?
    /// The run to archive, once confirmed.
    @State private var runToArchive: ProjectModel.RunEntry?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                settings.padding()
                Divider()
                runList.frame(maxHeight: .infinity)
            }
            .frame(width: 300)
            Divider()
            PreviewPanel(model: model.preview)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.datasetFingerprint) {
            await model.preview.loadSparseModel(root: model.root, fingerprint: model.datasetFingerprint)
        }
        .task(id: PreviewedRun(folder: previewedRun?.folder, status: previewedRun?.run.status, archive: previewedRun?.archive)) {
            guard let run = previewedRun else { return }
            let isTraining = run.run.status == .running
            repeat {
                await model.preview.showNewestSnapshot(of: run.folder, isTraining: isTraining)
                guard isTraining else { return }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
        .confirmationDialog("Archive the splats of this run?", isPresented: isPresented($runToArchive), presenting: runToArchive) { run in
            Button("Archive") { model.archive(run) }
        } message: { _ in
            Text("They go into one file, 6 to 8 times smaller, and the original PLY is deleted. Restoring brings back the compressed splats, about 0.1 dB below the original.")
        }
    }

    private struct PreviewedRun: Hashable {
        let folder: URL?
        let status: TrainingRun.Status?
        let archive: URL?
    }

    private var previewedRun: ProjectModel.RunEntry? {
        selection.flatMap { folder in model.runs.first { $0.folder == folder } } ?? model.runs.first
    }

    @ViewBuilder private var runList: some View {
        if model.runs.isEmpty {
            ContentUnavailableView(
                "No Runs", systemImage: "cube.transparent",
                description: Text("Each training run gets its own folder in runs/."))
        } else {
            List(model.runs, selection: $selection) { RunRow(model: model, entry: $0, openInEditor: openInEditor) { runToArchive = $0 } }
                .listStyle(.inset)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Training").font(.headline)
                Spacer()
                if let start = model.trainingStartedAt {
                    ElapsedTime(since: start)
                    Button("Cancel", systemImage: "stop.fill") { model.cancel() }
                } else {
                    Button("Train", systemImage: "play.fill") {
                        selection = nil
                        model.train()
                    }
                        .disabled(!model.hasDataset || model.isBusy)
                        .keyboardShortcut("t")
                }
            }
            Form {
                Picker("Trainer", selection: $model.trainer) {
                    ForEach(Trainer.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .help("InstantGS is our own trainer, with the recipe of that method. Brush corrects the exposure of the photos, and can train by a number of steps.")
                Picker("Quality", selection: $model.trainingQuality) {
                    ForEach(TrainingQuality.allCases, id: \.self) { Text($0.label).tag(TrainingQuality?.some($0)) }
                    if model.trainer == .brush { Text("By steps").tag(TrainingQuality?.none) }
                }
                .help("Fast takes 1 to 2 minutes, High 2.5 to 4.5, for 200 to 1,000 photos. The steps follow from the number of photos.")
                if model.trainingQuality == nil { steps }
                Toggle("Score held-out views", isOn: $model.scoresHeldOutViews)
                    .help("Hold out every 8th image from training and report PSNR and SSIM on them.")
            }
            .disabled(model.isBusy)
            if !model.hasDataset {
                Label("Run the pipeline through Undistort first.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The settings of Brush by a number of steps.
    @ViewBuilder private var steps: some View {
        Picker("Steps", selection: $model.trainingParameters.iterations) {
            // The newest run may have used another count: keep it selectable.
            let counts = Set([5_000, 10_000, 15_000, 30_000, 50_000, model.trainingParameters.iterations])
            ForEach(counts.sorted(), id: \.self) { Text($0.formatted()).tag($0) }
        }
        Picker("SH degree", selection: $model.trainingParameters.shDegree) {
            ForEach(0...3, id: \.self) { Text("\($0)").tag($0) }
        }
        Picker("Refine every", selection: $model.trainingParameters.refineEvery) {
            Text("200 steps (default)").tag(Int?.none)
            // The newest run may have used another interval: keep it selectable.
            let intervals = Set([500, 1_000] + [model.trainingParameters.refineEvery].compactMap { $0 })
            ForEach(intervals.sorted(), id: \.self) { Text("\($0.formatted()) steps").tag(Int?.some($0)) }
        }
        .help("Brush grows and prunes splats this often. It advises about the number of images that cover the scene: on a room of 986 images, 1,000 halved the splats and the time at the same PSNR.")
    }
}

extension Trainer {
    var label: String {
        switch self {
        case .instantGS: "InstantGS"
        case .brush: "Brush"
        }
    }
}

extension TrainingQuality {
    var label: String {
        switch self {
        case .fast: "Fast"
        case .high: "High"
        }
    }
}

private struct RunRow: View {
    let model: ProjectModel
    let entry: ProjectModel.RunEntry
    let openInEditor: (ProjectModel.RunEntry) -> Void
    let archive: (ProjectModel.RunEntry) -> Void

    var body: some View {
        let run = entry.run
        HStack(alignment: .firstTextBaseline) {
            status
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                    if run.dataset != model.datasetFingerprint {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .help("Trained on an older dataset.")
                    }
                    if model.archivingRun == entry.folder {
                        ProgressView().controlSize(.mini)
                    } else if entry.archive != nil {
                        Image(systemName: "archivebox")
                            .foregroundStyle(.secondary)
                            .help("Archived. Restore the run to see or edit its splats.")
                    }
                }
                Text(settings)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if run.status == .running, let progress = model.trainingProgress {
                    HStack {
                        Text(progress.stage)
                        if let fraction = progress.fraction { ProgressView(value: fraction) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .help(run.error ?? "")
                }
            }
        }
        .contextMenu {
            Button("Open in Editor") { openInEditor(entry) }
                .disabled(entry.run.status == .running || entry.archive != nil)
            if entry.archive == nil {
                Button("Archive…") { archive(entry) }
                    .disabled(entry.run.status == .running || model.archivingRun != nil)
            } else {
                Button("Restore") { model.restore(entry) }
                    .disabled(model.archivingRun != nil)
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
        }
    }

    /// "InstantGS · High · 4,799 steps", or "Brush · 30,000 steps · SH 3 · refine 500" for a run by steps.
    private var settings: String {
        let parameters = entry.run.parameters, steps = "\(parameters.iterations.formatted()) steps", trainer = (parameters.trainer ?? .brush).label
        if let quality = parameters.quality { return [trainer, quality.label, steps].joined(separator: " · ") }
        return ([trainer, steps, "SH \(parameters.shDegree)"] + [parameters.refineEvery.map { "refine \($0.formatted())" }].compactMap { $0 })
            .joined(separator: " · ")
    }

    @ViewBuilder private var status: some View {
        switch entry.run.status {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    /// "26.18 dB · SSIM 0.897 · 25m 3s", or the error of a failed run.
    private var detail: String {
        let run = entry.run
        switch run.status {
        case .running: return "Running"
        case .failed: return run.error ?? "Failed"
        case .done:
            var parts: [String] = []
            if let evaluation = run.evaluations.last {
                parts.append(evaluation.psnr.formatted(.number.precision(.fractionLength(2))) + " dB")
                parts.append("SSIM " + evaluation.ssim.formatted(.number.precision(.fractionLength(3))))
            }
            let seconds = run.finishedAt.map { $0.timeIntervalSince(run.startedAt) } ?? 0
            parts.append(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
            return parts.joined(separator: " · ")
        }
    }
}
