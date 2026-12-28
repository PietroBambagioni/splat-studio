import StudioCore
import SwiftUI

struct ProjectView: View {
    enum Tab: String { case frames, training, editor }

    @Bindable var model: ProjectModel
    @State private var choosingSources = false
    #if DEBUG
    // For automated screenshots: `-tab training`.
    @State private var tab = UserDefaults.standard.string(forKey: "tab").flatMap(Tab.init(rawValue:)) ?? .frames
    #else
    @State private var tab = Tab.frames
    #endif

    var body: some View {
        VStack(spacing: 0) {
            // The editor gets the whole window.
            if tab != .editor {
                HStack(alignment: .top, spacing: 0) {
                    SourcesPanel(model: model, choosingSources: $choosingSources)
                    Divider()
                    PipelinePanel(model: model)
                }
                .frame(height: 320)
                Divider()
            }
            switch tab {
            case .frames: FrameGridView(model: model)
            case .training:
                TrainingView(model: model) { entry in
                    tab = .editor
                    Task { await model.editor.open(run: entry) }
                }
            case .editor: EditorView(model: model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $tab) {
                    Text("Frames").tag(Tab.frames)
                    Text("Training").tag(Tab.training)
                    Text("Editor").tag(Tab.editor)
                }
                .pickerStyle(.segmented)
            }
        }
        .navigationTitle(model.manifest.name)
        .navigationSubtitle(model.root.path(percentEncoded: false))
        .fileImporter(isPresented: $choosingSources, allowedContentTypes: [.movie, .image], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { Task { await model.importSources(urls) } }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy else { return false }
            Task { await model.importSources(urls) }
            return true
        }
        .task(id: model.isRunning) {
            while model.isRunning, !Task.isCancelled {
                await model.refreshManifest()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .alert("Splat Studio", isPresented: errorShown(model.errorMessage) { model.errorMessage = nil }) {
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

private struct SourcesPanel: View {
    let model: ProjectModel
    @Binding var choosingSources: Bool
    /// The source waiting for the user to confirm its removal.
    @State private var removal: SourceFile?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sources").font(.headline)
                Spacer()
                if model.isImporting { ProgressView().controlSize(.small) }
                Button("Import…", systemImage: "plus") { choosingSources = true }
                    .disabled(model.isBusy)
            }
            if model.manifest.sources.isEmpty {
                ContentUnavailableView(
                    "No Sources", systemImage: "film.stack",
                    description: Text("Import videos or photos, or drop them here."))
            } else {
                List(model.manifest.sources, id: \.path) { source in
                    HStack {
                        Text(URL(filePath: source.path).lastPathComponent)
                        Spacer()
                        Text(source.size, format: .byteCount(style: .file)).foregroundStyle(.secondary)
                    }
                    .contextMenu {
                        Button("Remove from Project…") { removal = source }
                            .disabled(model.isBusy)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([model.root.appending(path: source.path)])
                        }
                    }
                }
                .listStyle(.bordered)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .confirmationDialog(
            "Remove \(removal.map { URL(filePath: $0.path).lastPathComponent } ?? "the source") from the project?",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal
        ) { source in
            Button("Remove", role: .destructive) { Task { await model.removeSource(source) } }
        } message: { _ in
            Text("Its copy in source/ is deleted; the file it was imported from is not touched. The pipeline then runs again from the frames.")
        }
    }
}

private struct PipelinePanel: View {
    @Bindable var model: ProjectModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Pipeline").font(.headline)
                Spacer()
                if let start = model.runStartedAt {
                    ElapsedTime(since: start)
                    Button("Cancel", systemImage: "stop.fill") { model.cancel() }
                } else {
                    Button("Run", systemImage: "play.fill") { model.run(through: .undistort) }
                        .disabled(model.manifest.sources.isEmpty || model.isBusy)
                        .keyboardShortcut("r")
                }
            }
            Form {
                // In a macOS form a stepper's own label lands in the label column, so the value is
                // a separate text next to an unlabelled stepper.
                LabeledContent("Frames to keep") {
                    HStack(spacing: 6) {
                        Text("\(model.parameters.targetFrames)").monospacedDigit()
                        Stepper("Frames to keep", value: $model.parameters.targetFrames, in: 25...2000, step: 25)
                            .labelsHidden()
                    }
                }
                LabeledContent("Candidates per frame") {
                    HStack(spacing: 6) {
                        Text("\(model.parameters.candidatesPerFrame)").monospacedDigit()
                        Stepper("Candidates per frame", value: $model.parameters.candidatesPerFrame, in: 1...5)
                            .labelsHidden()
                    }
                }
                Picker("Longest side", selection: $model.parameters.maxDimension) {
                    ForEach([1280, 1600, 1920, 2560, 3840], id: \.self) { Text("\($0) px").tag($0) }
                }
                Picker("Matching", selection: $model.sfmParameters.matcher) {
                    Text("Automatic").tag(SfMStep.Matcher.automatic)
                    Text("Sequential (video)").tag(SfMStep.Matcher.sequential)
                    Text("Exhaustive (GPU)").tag(SfMStep.Matcher.exhaustive)
                }
            }
            .disabled(model.isBusy)
            if model.runClearsOverrides {
                Label("The next run extracts other frames and clears the manual choices.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            StepRow(title: "Frames", record: model.manifest.steps[.frames], progress: model.progress(of: .frames))
            StepRow(title: "Blur", record: model.manifest.steps[.blur], progress: model.progress(of: .blur))
            StepRow(
                title: "SfM", record: model.manifest.steps[.sfm], progress: model.progress(of: .sfm),
                summary: model.sfmReport.map(sfmSummary))
            StepRow(title: "Undistort", record: model.manifest.steps[.undistort], progress: model.progress(of: .undistort))
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A spinner and the time elapsed since a start date, refreshed every second.
struct ElapsedTime: View {
    let since: Date

    var body: some View {
        ProgressView().controlSize(.small)
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(Duration.seconds(context.date.timeIntervalSince(since)), format: .time(pattern: .minuteSecond))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

/// "247 of 250 images · 0.77 px", plus the number of models when COLMAP split the scene.
private func sfmSummary(_ report: SfMReport) -> String {
    guard let largest = report.models.first else { return "No model" }
    var parts = [
        "\(largest.registeredImages) of \(report.images) images",
        largest.meanReprojectionError.formatted(.number.precision(.fractionLength(2))) + " px",
    ]
    if report.models.count > 1 { parts.append("\(report.models.count) models") }
    return parts.joined(separator: " · ")
}

private struct StepRow: View {
    let title: String
    let record: StepRecord?
    let progress: StepProgress?
    var summary: String?

    var body: some View {
        HStack {
            status
            Text(title)
            Spacer()
            if let progress {
                Text(progress.stage).foregroundStyle(.secondary).lineLimit(1)
                if let fraction = progress.fraction {
                    ProgressView(value: fraction).frame(width: 80)
                }
            } else {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(record?.error ?? "")
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch record?.status {
        case nil: Image(systemName: "circle").foregroundStyle(.secondary)
        case .running?: ProgressView().controlSize(.mini)
        case .done?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed?: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    private var detail: String {
        guard let record else { return "Not run" }
        switch record.status {
        case .running: return "Running"
        case .failed: return record.error ?? "Failed"
        case .done:
            let seconds = record.finishedAt.map { $0.timeIntervalSince(record.startedAt) } ?? 0
            let time = Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
            return summary.map { "\($0) · \(time)" } ?? "Done in \(time)"
        }
    }
}
