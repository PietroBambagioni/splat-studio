import Foundation
import WebKit

public enum EditorError: Error, Equatable, LocalizedError {
    case missingFile(String)
    case loadTimedOut
    case busy
    case exportNotStarted
    case unexpectedResult

    public var errorDescription: String? {
        switch self {
        case .missingFile(let path): "\(path) is not in the project."
        case .loadTimedOut: "The editor did not finish loading the files."
        case .busy: "The editor is still exporting."
        case .exportNotStarted: "The editor finished the export without writing a file."
        case .unexpectedResult: "The editor returned an unexpected result."
        }
    }
}

/// A layer open in the editor, as `window.editor.layers.list()` describes it.
public struct EditorLayer: Decodable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let visible: Bool
    /// Splats in the layer, deleted ones included.
    public let total: Int
    public let selected: Int
    public let deleted: Int
}

/// SuperSplat in a web view, driven through its `window.editor` API: opens project files as
/// layers and exports a layer to a PLY file.
@MainActor
public final class EditorSession: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    public let webView: WKWebView
    private let handler: EditorSchemeHandler
    private let project: URL
    private var navigation: CheckedContinuation<Void, any Error>?
    /// The export `exportPLY` waits for, and its download once it starts. The token tells a late
    /// timeout of an earlier export from the current one.
    private var export: (
        token: UUID, destination: URL, finished: CheckedContinuation<Void, any Error>, download: WKDownload?
    )?
    /// Downloads SuperSplat started on its own, with where they are written.
    private var otherDownloads: [ObjectIdentifier: URL] = [:]

    /// For downloads SuperSplat starts on its own (its File menu): gets the suggested file name and
    /// returns where to write the file, or nil to cancel. A file already there is replaced. Without
    /// it those downloads are cancelled.
    public var chooseDestination: ((String) async -> URL?)?
    /// How each of those downloads ended: where it was written, and the error if it failed.
    public var downloadEnded: ((URL, (any Error)?) -> Void)?

    /// Serves the SuperSplat build in `superSplat` and the files of `project`.
    public init(superSplat: URL, project: URL) {
        let configuration = WKWebViewConfiguration()
        // SuperSplat keeps session state in web storage; a leftover session can open dialogs that
        // block a load (spike, see DECISIONS.md).
        configuration.websiteDataStore = .nonPersistent()
        handler = EditorSchemeHandler(app: superSplat, project: project)
        configuration.setURLSchemeHandler(handler, forURLScheme: EditorSchemeHandler.scheme)
        webView = WKWebView(frame: .zero, configuration: configuration)
        self.project = project
        super.init()
        webView.navigationDelegate = self
        #if DEBUG
        webView.isInspectable = true
        #endif
    }

    /// Opens the editor with `files` as layers and returns once SuperSplat has loaded them all.
    /// Anything open before is discarded.
    @discardableResult
    public func open(_ files: [EditorFile], timeout: Duration = .seconds(60)) async throws -> [EditorLayer] {
        for file in files where !FileManager.default.fileExists(atPath: project.appending(path: file.path).path(percentEncoded: false)) {
            throw EditorError.missingFile(file.path)
        }
        navigation?.resume(throwing: CancellationError())
        try await withCheckedThrowingContinuation { continuation in
            navigation = continuation
            webView.load(URLRequest(url: EditorSchemeHandler.pageURL(loading: files)))
        }
        // The page finishes before SuperSplat's modules have imported the files.
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while try await call("return window.editor ? window.editor.layers.list().length : 0") as? Int ?? 0 < files.count {
            guard clock.now < deadline else { throw EditorError.loadTimedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
        // Not `viewport.ready()`: it waits for a frame, and WebKit draws none while the view is hidden.
        // SuperSplat's own dirty flag also counts selections, and `documentChanged` counts showing
        // and hiding layers: what is left are changes to the splats.
        try await call("""
            const editor = window.editor;
            const visibility = () => editor.layers.list().map((l) => l.visible).join();
            let shown = visibility();
            window.studioUnsaved = false;
            editor.on('documentChanged', () => {
              const now = visibility();
              if (now === shown) window.studioUnsaved = true;
              shown = now;
            });
            """)
        return try await layers()
    }

    public func layers() async throws -> [EditorLayer] {
        let json = try await call("""
            return JSON.stringify(window.editor.layers.list().map((l) => ({
              id: l.id, name: l.name, visible: l.visible, total: l.total, selected: l.selected, deleted: l.deleted
            })));
            """)
        guard let json = json as? String else { throw EditorError.unexpectedResult }
        return try JSONDecoder().decode([EditorLayer].self, from: Data(json.utf8))
    }

    /// Whether the splats changed since `open` or `markSaved`: what a reload would lose.
    public func hasUnsavedEdits() async throws -> Bool {
        try await call("return window.studioUnsaved === true") as? Bool ?? false
    }

    /// Call once an export holds the current state.
    public func markSaved() async throws {
        try await call("window.studioUnsaved = false")
    }

    /// Writes layer `id`, without its deleted splats, as a binary PLY at `destination`. Fails if
    /// SuperSplat's export returns and no download has started `startTimeout` later: nothing else
    /// would end the wait, and the editor would stay busy.
    public func exportPLY(layer id: Int, to destination: URL, startTimeout: Duration = .seconds(10)) async throws {
        guard export == nil else { throw EditorError.busy }
        let token = UUID()
        try await withCheckedThrowingContinuation { (finished: CheckedContinuation<Void, any Error>) in
            export = (token, destination, finished, nil)
            Task {
                do {
                    // The export triggers a download, handled by the delegate methods below.
                    try await call(
                        "await window.editor.files.export({ format: 'ply', scope: 'layer', layer: id, filename })",
                        arguments: ["id": id, "filename": destination.lastPathComponent])
                    try await Task.sleep(for: startTimeout)
                    if export?.token == token, export?.download == nil {
                        finishExport(.failure(EditorError.exportNotStarted))
                    }
                } catch {
                    if export?.token == token { finishExport(.failure(error)) }
                }
            }
        }
    }

    /// Runs `body` as an async JavaScript function in the page.
    @discardableResult
    func call(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: arguments, contentWorld: .page)
    }

    private func finishExport(_ result: Result<Void, any Error>) {
        export?.finished.resume(with: result)
        export = nil
    }

    private func downloadStopped(_ download: WKDownload, error: (any Error)?) {
        if let export, download === export.download {
            finishExport(error.map { .failure($0) } ?? .success(()))
        } else if let destination = otherDownloads.removeValue(forKey: ObjectIdentifier(download)) {
            downloadEnded?(destination, error)
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.navigation?.resume()
        self.navigation = nil
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        self.navigation?.resume(throwing: error)
        self.navigation = nil
    }

    public func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        self.navigation?.resume(throwing: error)
        self.navigation = nil
    }

    public func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        (navigationAction.shouldPerformDownload ? .download : .allow, preferences)
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    public func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        navigationResponse.canShowMIMEType ? .allow : .download
    }

    public func webView(
        _ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload
    ) {
        download.delegate = self
    }

    // MARK: - WKDownloadDelegate

    public func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
    ) async -> URL? {
        // While `exportPLY` waits, the first download is its export.
        if let export, export.download == nil {
            self.export?.download = download
            try? FileManager.default.removeItem(at: export.destination)
            return export.destination
        }
        guard let destination = await chooseDestination?(suggestedFilename) else { return nil }
        try? FileManager.default.removeItem(at: destination)
        otherDownloads[ObjectIdentifier(download)] = destination
        return destination
    }

    public func downloadDidFinish(_ download: WKDownload) {
        downloadStopped(download, error: nil)
    }

    public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloadStopped(download, error: error)
    }
}
