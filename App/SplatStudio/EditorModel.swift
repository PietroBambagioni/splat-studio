import AppKit
import StudioCore
import StudioEditor

/// The Editor tab: SuperSplat with a run's export or a saved edit, or two of them to compare.
@Observable
final class EditorModel {
    /// A file the editor can open.
    struct Item: Identifiable, Hashable {
        let source: EditRecord.Source
        /// Path in the project.
        let path: String
        let date: Date
        let detail: String
        /// What an edit was saved from.
        var origin: String?
        var id: EditRecord.Source { source }

        /// Layer name in SuperSplat; its extension picks the reader.
        var layerName: String {
            switch source {
            case .run(let folder, let step): "run-\(folder)-step\(step).ply"
            case .edit(let id): "edit-\(id).ply"
            }
        }
    }

    let store: ProjectStore
    /// Nil when the SuperSplat build is missing from the app bundle.
    let session: EditorSession?
    /// The newest export of each run that is not training, newest run first.
    private(set) var runs: [Item] = []
    /// Saved edits, newest first.
    private(set) var edits: [Item] = []
    /// What the editor shows: one item, or two compared.
    private(set) var opened: [Item] = []
    private(set) var isLoading = false
    private(set) var isSaving = false
    /// Items to open once the user agrees to discard the unsaved edits.
    var pendingOpen: [Item]?
    var errorMessage: String?
    /// Start dates of the runs by folder, to describe where edits came from.
    @ObservationIgnored private var runDates: [String: Date] = [:]

    init(store: ProjectStore) {
        self.store = store
        // `dist` is the SuperSplat build, spike/tools/supersplat-v3.10.2/dist, copied as is.
        session = Bundle.main.url(forResource: "dist", withExtension: nil).map {
            EditorSession(superSplat: $0, project: store.root)
        }
        guard let session else {
            errorMessage = "The SuperSplat build is missing from the app bundle."
            return
        }
        // Exports from SuperSplat's own File menu (other formats, a web viewer) go where the user
        // picks; Save is what keeps an edit in the project.
        session.chooseDestination = { [weak session] name in
            guard let window = session?.webView.window else { return nil }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.canCreateDirectories = true
            return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
        }
        session.downloadEnded = { [weak self] url, error in
            guard let error else { return }
            self?.errorMessage = "Cannot export \(url.lastPathComponent): \(message(for: error))"
        }
    }

    var canSave: Bool { opened.count == 1 && !isLoading && !isSaving }

    /// Whether closing the editor would lose edits; also true if it does not answer.
    func hasUnsavedEdits() async -> Bool {
        guard let session, !opened.isEmpty else { return false }
        return (try? await session.hasUnsavedEdits()) ?? true
    }

    /// Lists the runs' exports and the saved edits.
    func reload(runs entries: [ProjectModel.RunEntry]) {
        runDates = Dictionary(entries.map { ($0.folder.lastPathComponent, $0.run.startedAt) }) { first, _ in first }
        do {
            runs = try entries.compactMap { try item(for: $0) }
        } catch {
            errorMessage = "Cannot list the runs' exports: \(message(for: error))"
        }
        reloadEdits()
    }

    /// The newest export of a run, nil while it trains (Brush writes exports in place).
    func item(for entry: ProjectModel.RunEntry) throws -> Item? {
        guard entry.run.status != .running, let newest = try TrainingRun.exports(in: entry.folder).last else { return nil }
        let folder = entry.folder.lastPathComponent
        return Item(
            source: .run(folder: folder, step: newest.step),
            path: "\(TrainingRun.directory)/\(folder)/\(newest.url.lastPathComponent)", date: entry.run.startedAt,
            detail: "Step \(newest.step.formatted()) · SH \(entry.run.parameters.shDegree)")
    }

    /// Opens the newest export of a run.
    func open(run entry: ProjectModel.RunEntry) async {
        do {
            guard let item = try item(for: entry) else {
                errorMessage = "The run has no export to open."
                return
            }
            await open([item])
        } catch {
            errorMessage = "Cannot list the run's exports: \(message(for: error))"
        }
    }

    /// Opens `items`, after asking when that would discard unsaved edits.
    func open(_ items: [Item]) async {
        guard let session, !items.isEmpty, !isLoading, !isSaving else { return }
        do {
            if try await session.hasUnsavedEdits() {
                pendingOpen = items
                return
            }
        } catch {
            errorMessage = message(for: error)
            return
        }
        await load(items)
    }

    /// Opens `items`, discarding whatever the editor shows.
    func load(_ items: [Item]) async {
        guard let session, !isLoading, !isSaving else { return }
        pendingOpen = nil
        isLoading = true
        defer { isLoading = false }
        do {
            try await session.open(items.map { EditorFile(path: $0.path, name: $0.layerName) })
            opened = items
        } catch {
            opened = []
            errorMessage = "Cannot open the editor: \(message(for: error))"
        }
    }

    /// Exports the open layer to `edits/`. The editor then shows that edit.
    func save() async {
        guard let session, let source = opened.first?.source, canSave else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let layers = try await session.layers()
            guard let layer = layers.first, layers.count == 1 else {
                errorMessage = "Save needs exactly one layer in the editor; it has \(layers.count)."
                return
            }
            // On the project's volume, so saving moves the file instead of copying it.
            let folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: store.root, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "export.ply")
            try await session.exportPLY(layer: layer.id, to: file)
            let id = try await store.saveEdit(file, source: source)
            try await session.markSaved()
            reloadEdits()
            opened = edits.filter { $0.source == .edit(id: id) }
        } catch {
            errorMessage = "Cannot save the edit: \(message(for: error))"
        }
    }

    private func reloadEdits() {
        do {
            let saved = try store.edits()
            let editDates = Dictionary(saved.map { ($0.id, $0.record.savedAt) }) { first, _ in first }
            let date = { (date: Date?, fallback: String) in date?.formatted(date: .abbreviated, time: .shortened) ?? fallback }
            edits = saved.map { edit in
                let origin = switch edit.record.source {
                case .run(let folder, let step): "From run of \(date(runDates[folder], folder)), step \(step.formatted())"
                case .edit(let id): "From edit of \(date(editDates[id], id))"
                }
                return Item(
                    source: .edit(id: edit.id), path: "\(EditRecord.directory)/\(edit.id).ply", date: edit.record.savedAt,
                    detail: "\(edit.record.splatCount.formatted()) splats", origin: origin)
            }
        } catch {
            errorMessage = "Cannot list the saved edits: \(message(for: error))"
        }
    }
}
