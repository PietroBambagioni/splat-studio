import AppKit
import StudioCore
import SwiftUI

/// Settings of the next Brush run on the left, the project's runs on the right.
struct TrainingView: View {
    @Bindable var model: ProjectModel

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            settings
                .padding()
                .frame(width: 300, alignment: .top)
            Divider()
            Group {
                if model.runs.isEmpty {
                    ContentUnavailableView(
                        "No Runs", systemImage: "cube.transparent",
                        description: Text("Each training run gets its own folder in runs/."))
                } else {
                    List(model.runs) { RunRow(model: model, entry: $0) }
                        .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    Button("Train", systemImage: "play.fill") { model.train() }
                        .disabled(!model.hasDataset || model.isBusy)
                        .keyboardShortcut("t")
                }
            }
            Form {
                Picker("Steps", selection: $model.trainingParameters.iterations) {
                    // The newest run may have used another count: keep it selectable.
                    let counts = Set([5_000, 10_000, 15_000, 30_000, 50_000, model.trainingParameters.iterations])
                    ForEach(counts.sorted(), id: \.self) { Text($0.formatted()).tag($0) }
                }
                Picker("SH degree", selection: $model.trainingParameters.shDegree) {
                    ForEach(0...3, id: \.self) { Text("\($0)").tag($0) }
                }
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
}

private struct RunRow: View {
    let model: ProjectModel
    let entry: ProjectModel.RunEntry

    var body: some View {
        let run = entry.run
        HStack {
            status
            VStack(alignment: .leading, spacing: 2) {
                Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                Text("\(run.parameters.iterations.formatted()) steps · SH \(run.parameters.shDegree)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if run.dataset != model.datasetFingerprint {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .help("Trained on an older dataset.")
            }
            Spacer()
            if run.status == .running, let progress = model.trainingProgress {
                Text(progress.stage).foregroundStyle(.secondary)
                if let fraction = progress.fraction {
                    ProgressView(value: fraction).frame(width: 120)
                }
            } else {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(run.error ?? "")
            }
        }
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
        }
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
