import AppKit
import StudioCore

/// Recent projects and the project open in the window. One project is open at a time, so a
/// single `ProjectStore` writes each `project.json`.
@Observable
final class ProjectLibrary {
    private static let recentsKey = "recentProjects"
    private static let maxRecents = 20

    private(set) var recents: [URL]
    private(set) var current: ProjectModel?
    var errorMessage: String?

    init() {
        recents = (UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []).map(Self.normalized)
        #if DEBUG
        // For automated screenshots without clicks:
        // `SplatStudio -openProject /path/to/project [-runThrough sfm | -train YES [-trainer brush]
        // [-trainQuality fast | -trainSteps 7000 [-trainRefineEvery 1000]] [-trainScore YES]]`.
        if let path = UserDefaults.standard.string(forKey: "openProject") {
            let url = Self.normalized(path)
            let last = UserDefaults.standard.string(forKey: "runThrough").flatMap(StepID.init(rawValue:))
            let train = UserDefaults.standard.bool(forKey: "train")
            let steps = UserDefaults.standard.integer(forKey: "trainSteps")
            let refineEvery = UserDefaults.standard.integer(forKey: "trainRefineEvery")
            let trainer = UserDefaults.standard.string(forKey: "trainer").flatMap(Trainer.init(rawValue:))
            let quality = UserDefaults.standard.string(forKey: "trainQuality").flatMap(TrainingQuality.init(rawValue:))
            let scores = UserDefaults.standard.bool(forKey: "trainScore")
            Task {
                await load(url) { try ProjectStore.open(at: url) }
                if let last { current?.run(through: last) }
                if train {
                    if let trainer { current?.trainer = trainer }
                    if let quality { current?.trainingQuality = quality }
                    if steps > 0 {
                        current?.trainer = .brush
                        current?.trainingQuality = nil
                        current?.trainingParameters.iterations = steps
                    }
                    if scores { current?.scoresHeldOutViews = true }
                    if refineEvery > 0 { current?.trainingParameters.refineEvery = refineEvery }
                    current?.train()
                }
            }
        }
        #endif
    }

    func open(_ url: URL) {
        let url = Self.normalized(url.path(percentEncoded: false))
        guard current?.root != url, canSwitch() else { return }
        Task { await load(url) { try ProjectStore.open(at: url) } }
    }

    func forget(_ url: URL) {
        recents.removeAll { $0 == url }
        save()
    }

    func chooseNew() {
        guard canSwitch() else { return }
        let panel = NSSavePanel()
        panel.title = "New Project"
        panel.prompt = "Create"
        panel.nameFieldStringValue = "Untitled Scene"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        let url = Self.normalized(chosen.path(percentEncoded: false))
        Task { await load(url) { try ProjectStore.create(at: url, name: url.lastPathComponent) } }
    }

    func chooseExisting() {
        let panel = NSOpenPanel()
        panel.title = "Open Project"
        panel.message = "Choose a project folder (it contains \(ProjectStore.manifestName))."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// Whether another project can replace the current one. A job left running in a project that
    /// is no longer shown could not be cancelled, and opening that project again would put a second
    /// store on its folder while the job still writes there.
    private func canSwitch() -> Bool {
        guard current?.isBusy == true else { return true }
        errorMessage = "Wait for \(current?.manifest.name ?? "the project") to finish, or cancel it, before switching."
        return false
    }

    private func load(_ url: URL, _ makeStore: () throws -> ProjectStore) async {
        do {
            current = await ProjectModel(store: try makeStore())
            recents = [url] + recents.filter { $0 != url }.prefix(Self.maxRecents - 1)
            save()
        } catch {
            errorMessage = "Cannot open \(url.lastPathComponent): \(message(for: error))"
        }
    }

    /// One URL per folder: panels return folders without the trailing slash, paths rebuilt as
    /// directories have it, and two URLs for one project would open two stores on it.
    private static func normalized(_ path: String) -> URL {
        URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
    }

    private func save() {
        UserDefaults.standard.set(recents.map { $0.path(percentEncoded: false) }, forKey: Self.recentsKey)
    }
}
