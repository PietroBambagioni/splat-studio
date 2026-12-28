import SwiftUI

@main
struct SplatStudioApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Splat Studio", id: "main") {
            ContentView()
                .environment(delegate.library)
                .frame(minWidth: 960, minHeight: 640)
        }
    }
}

/// Holds the library, to ask before the app quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = ProjectLibrary()

    /// Jobs and edits outlive the window, which the Dock icon opens again. Quitting with it would ask too late to
    /// keep it open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard library.current != nil else { return .terminateNow }
        Task { sender.reply(toApplicationShouldTerminate: await library.canQuit()) }
        return .terminateLater
    }
}

struct ContentView: View {
    @Environment(ProjectLibrary.self) private var library

    var body: some View {
        NavigationSplitView {
            ProjectsSidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let project = library.current {
                ProjectView(model: project)
                    .id(project.root)
            } else {
                ContentUnavailableView(
                    "No Project", systemImage: "cube.transparent",
                    description: Text("Create a project or open an existing one."))
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("New Project", systemImage: "plus") { library.chooseNew() }
                    .keyboardShortcut("n")
                Button("Open Project", systemImage: "folder") { library.chooseExisting() }
                    .keyboardShortcut("o")
            }
        }
        .alert("Splat Studio", isPresented: errorShown(library.errorMessage) { library.errorMessage = nil }) {
        } message: {
            Text(library.errorMessage ?? "")
        }
    }
}

private struct ProjectsSidebar: View {
    @Environment(ProjectLibrary.self) private var library

    var body: some View {
        List(selection: Binding(get: { library.current?.root }, set: { if let url = $0 { library.open(url) } })) {
            Section("Recent Projects") {
                ForEach(library.recents, id: \.self) { url in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent)
                        Text(url.deletingLastPathComponent().path(percentEncoded: false))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .tag(url)
                    .contextMenu {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("Remove from List") { library.forget(url) }
                    }
                }
            }
        }
    }
}

/// An alert binding that is shown while `message` is set and calls `dismiss` when closed.
func errorShown(_ message: String?, dismiss: @escaping () -> Void) -> Binding<Bool> {
    Binding(get: { message != nil }, set: { if !$0 { dismiss() } })
}

/// The message shown for an error: its localized description if it has one.
func message(for error: any Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}
