import AppKit
import StudioCore
import SwiftUI
import WebKit

/// Runs' exports and saved edits on the left, SuperSplat on the right. Double-click opens a file;
/// two selected files compare as two layers.
struct EditorView: View {
    let model: ProjectModel
    @State private var selection = Set<EditRecord.Source>()

    var body: some View {
        @Bindable var editor = model.editor
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                header.padding()
                Divider()
                list.frame(maxHeight: .infinity)
            }
            .frame(width: 300)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.runs.map { "\($0.folder.lastPathComponent) \($0.run.status) \($0.archive != nil)" }) {
            editor.reload(runs: model.runs)
            #if DEBUG
            await openFromArguments()
            #endif
        }
        .confirmationDialog(
            "Discard the unsaved edits?", isPresented: isPresented($editor.pendingOpen), presenting: editor.pendingOpen
        ) { items in
            Button("Discard Edits", role: .destructive) { Task { await editor.load(items) } }
        } message: { _ in
            Text("Save them first to keep them in edits/.")
        }
        .alert("Splat Studio", isPresented: errorShown(editor.errorMessage) { editor.errorMessage = nil }) {
        } message: {
            Text(editor.errorMessage ?? "")
        }
    }

    private var editor: EditorModel { model.editor }

    private var header: some View {
        HStack {
            Text("Editor").font(.headline)
            Spacer()
            if editor.isLoading || editor.isSaving { ProgressView().controlSize(.small) }
            Button("Save", systemImage: "square.and.arrow.down") { Task { await editor.save() } }
                .disabled(!editor.canSave)
                .keyboardShortcut("s")
                .help(editor.opened.count > 1
                      ? "Saving works on one file, not on a comparison."
                      : "Save the open file with its edits as a new edit in edits/.")
        }
    }

    @ViewBuilder private var list: some View {
        if editor.runs.isEmpty && editor.edits.isEmpty {
            ContentUnavailableView(
                "Nothing to Edit", systemImage: "cube.transparent",
                description: Text("A finished run's last export opens here."))
        } else {
            List(selection: $selection) {
                if !editor.edits.isEmpty {
                    Section("Edits") {
                        ForEach(editor.edits) { ItemRow(item: $0, isOpen: editor.opened.contains($0)) }
                    }
                }
                if !editor.runs.isEmpty {
                    Section("Runs") {
                        ForEach(editor.runs) { ItemRow(item: $0, isOpen: editor.opened.contains($0)) }
                    }
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: EditRecord.Source.self) { sources in
                let items = items(sources)
                Button("Open") { Task { await editor.open(items) } }
                    .disabled(items.count != 1)
                Button("Compare") { Task { await editor.open(items) } }
                    .disabled(items.count != 2)
                Divider()
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(items.map { model.root.appending(path: $0.path) })
                }
            } primaryAction: { sources in
                let items = items(sources)
                if items.count <= 2 { Task { await editor.open(items) } }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let session = editor.session {
            EditorWebView(webView: session.webView)
                .overlay {
                    if editor.opened.isEmpty && !editor.isLoading {
                        ContentUnavailableView(
                            "No File Open", systemImage: "cube.transparent",
                            description: Text("Double-click a run or an edit. Select two and choose Compare to see them as two layers."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.background)
                    }
                }
        } else {
            ContentUnavailableView(
                "No Editor", systemImage: "exclamationmark.triangle",
                description: Text("The SuperSplat build is missing from the app bundle."))
        }
    }

    #if DEBUG
    /// For automated checks: `-editorOpen <run folder or edit id>[,<another>]` opens one file or
    /// compares two, then `-editorSave YES` saves the one open.
    private func openFromArguments() async {
        guard editor.opened.isEmpty, let names = UserDefaults.standard.string(forKey: "editorOpen") else { return }
        let items = names.split(separator: ",").compactMap { name in
            (editor.edits + editor.runs).first { item in
                switch item.source {
                case .run(let folder, _): folder == name
                case .edit(let id): id == name
                }
            }
        }
        await editor.open(items)
        if UserDefaults.standard.bool(forKey: "editorSave") { await editor.save() }
    }
    #endif

    /// The selected items in list order.
    private func items(_ sources: Set<EditRecord.Source>) -> [EditorModel.Item] {
        (editor.edits + editor.runs).filter { sources.contains($0.source) }
    }
}

private struct ItemRow: View {
    let item: EditorModel.Item
    let isOpen: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                // One line each: a row inserted while the list shows can keep the height of
                // its first line when a text wraps.
                Group {
                    Text(item.detail)
                    if let origin = item.origin { Text(origin).truncationMode(.middle) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if isOpen {
                Image(systemName: "eye").foregroundStyle(.secondary).help("In the editor")
            }
        }
    }
}

/// Hosts the session's web view, which outlives the tab: switching tabs keeps the editor's state.
private struct EditorWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// A binding that is true while `value` holds something; setting it false clears `value`.
func isPresented<T>(_ value: Binding<T?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}
