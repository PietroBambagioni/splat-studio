// Spike: host a local SuperSplat build in a WKWebView and check that it can serve as the
// studio's viewer/editor: WebGPU availability, load time of a large PLY, render speed,
// an edit through `window.editor`, and export back to disk through a WKDownload.
//
// Usage: SuperSplatHost --dist <supersplat/dist> --ply <file.ply> --out <dir> [--interactive]

import AppKit
import UniformTypeIdentifiers
import WebKit

struct Options {
    let dist: URL
    let ply: URL
    let out: URL
    let interactive: Bool

    static func parse(_ arguments: [String]) -> Options {
        var values: [String: String] = [:]
        var interactive = false
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--interactive": interactive = true
            case "--dist", "--ply", "--out": values[argument] = iterator.next()
            default: usage("unknown argument \(argument)")
            }
        }
        guard let dist = values["--dist"], let ply = values["--ply"], let out = values["--out"] else {
            usage("--dist, --ply and --out are required")
        }
        return Options(
            dist: URL(filePath: dist).standardizedFileURL,
            ply: URL(filePath: ply).standardizedFileURL,
            out: URL(filePath: out).standardizedFileURL,
            interactive: interactive
        )
    }

    private static func usage(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\nusage: SuperSplatHost --dist <dir> --ply <file> --out <dir> [--interactive]\n".utf8))
        exit(2)
    }
}

func log(_ message: String) {
    print("[host] \(message)")
    fflush(stdout)
}

/// A single-range `Range: bytes=…` request header (RFC 9110).
enum ByteRange: Equatable {
    case whole
    case partial(ClosedRange<Int>)
    case unsatisfiable

    /// Forms `a-b`, `a-` and `-n`; multi-range or malformed headers fall back to the whole file.
    init(header: String?, size: Int) {
        guard let header, header.hasPrefix("bytes="), !header.contains(",") else {
            self = .whole
            return
        }
        let spec = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard spec.count == 2 else {
            self = .whole
            return
        }
        let first = Int(spec[0])
        let last = Int(spec[1])
        if (!spec[0].isEmpty && first == nil) || (!spec[1].isEmpty && last == nil) {
            self = .whole
        } else if let start = first {
            let end = min(last ?? size - 1, size - 1)
            self = start < size && start <= end ? .partial(start...end) : .unsatisfiable
        } else if let suffix = last {
            self = suffix > 0 && size > 0 ? .partial(max(0, size - suffix)...(size - 1)) : .unsatisfiable
        } else {
            self = .whole
        }
    }
}

/// Serves `studio://app/project/<name>` from the PLY's directory and every other
/// `studio://app/<path>` from the SuperSplat build. Both live under one origin: a fetch from
/// the page to another host of the scheme is cross-origin and WebKit blocks it ("Load failed").
/// Supports single byte ranges, so SuperSplat streams large files with ranged reads instead of
/// downloading them whole; files are read off the main actor in chunks.
@MainActor
final class StudioSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "studio"
    static let host = "app"
    static let projectPrefix = "project/"
    nonisolated private static let chunkSize = 8 << 20

    private let app: URL
    private let project: URL
    // Keyed by task identity plus a per-request token: WebKit stops and frees tasks (the range
    // probe is aborted right after its headers), and a new task can reuse the freed address. The
    // token keeps a stopped request's reader from feeding its bytes into the new request.
    private var active: [ObjectIdentifier: (token: Int, task: any WKURLSchemeTask)] = [:]
    private var nextToken = 0

    init(app: URL, project: URL) {
        self.app = app
        self.project = project
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host() == Self.host else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        var relative = String((url.path().removingPercentEncoding ?? "").trimmingPrefix("/"))
        let root: URL
        if relative.hasPrefix(Self.projectPrefix) {
            root = project
            relative.removeFirst(Self.projectPrefix.count)
        } else {
            root = app
        }
        let file = root.appending(path: relative.isEmpty ? "index.html" : relative).standardizedFileURL
        guard file.path().hasPrefix(root.path()), let handle = try? FileHandle(forReadingFrom: file),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            task.didFinish()
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var headers = ["Content-Type": mime, "Accept-Ranges": "bytes"]
        let status: Int
        let span: ClosedRange<Int>?
        switch ByteRange(header: task.request.value(forHTTPHeaderField: "Range"), size: size) {
        case .whole:
            (status, span) = (200, size > 0 ? 0...(size - 1) : nil)
        case .partial(let range):
            (status, span) = (206, range)
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(size)"
        case .unsatisfiable:
            (status, span) = (416, nil)
            headers["Content-Range"] = "bytes */\(size)"
        }
        headers["Content-Length"] = String(span?.count ?? 0)
        task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        guard let span else {
            try? handle.close()
            task.didFinish()
            return
        }

        let id = ObjectIdentifier(task)
        nextToken += 1
        let token = nextToken
        active[id] = (token, task)
        // File reads happen off the main actor; the task itself never leaves it.
        Task.detached { [self] in
            defer { try? handle.close() }
            var remaining = span.count
            var chunk = Result { try handle.seek(toOffset: UInt64(span.lowerBound)) }.map { Data() }
            if case .success = chunk {
                chunk = Result { try handle.read(upToCount: min(Self.chunkSize, remaining)) ?? Data() }
            }
            while true {
                if case .success(let data) = chunk { remaining -= data.count }
                guard await deliver(chunk, to: id, token: token) else { return }
                chunk = Result { remaining > 0 ? try handle.read(upToCount: min(Self.chunkSize, remaining)) ?? Data() : Data() }
            }
        }
    }

    /// Hands a chunk to the task, if that request is still running; returns whether to keep reading.
    private func deliver(_ chunk: Result<Data, any Error>, to id: ObjectIdentifier, token: Int) -> Bool {
        guard let (activeToken, task) = active[id], activeToken == token else { return false }
        switch chunk {
        case .success(let data) where !data.isEmpty:
            task.didReceive(data)
            return true
        case .success:
            task.didFinish()
        case .failure(let error):
            task.didFailWithError(error)
        }
        active[id] = nil
        return false
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active[ObjectIdentifier(task)] = nil
    }
}

/// Forwards page console output and errors to stdout.
private let consoleBridge = """
(() => {
  const post = (level, args) => {
    const text = args.map((a) => {
      if (typeof a === 'string') return a;
      if (a instanceof Error) return a.stack || a.message;
      try { return JSON.stringify(a); } catch { return String(a); }
    }).join(' ');
    window.webkit.messageHandlers.host.postMessage({ level, text });
  };
  for (const level of ['log', 'info', 'warn', 'error']) {
    const original = console[level].bind(console);
    console[level] = (...args) => { post(level, args); original(...args); };
  }
  window.addEventListener('error', (e) => post('error', [`${e.message} @ ${e.filename}:${e.lineno}`]));
  window.addEventListener('unhandledrejection', (e) => post('error', ['unhandledrejection', e.reason]));
})();
"""

@MainActor
final class Host: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    private let options: Options
    private var window: NSWindow!
    private var webView: WKWebView!
    private var schemeHandler: StudioSchemeHandler!
    private var navigationFinished: CheckedContinuation<Void, any Error>?
    private var downloadFinished: CheckedContinuation<URL, any Error>?
    private var downloadDestination: URL?

    init(options: Options) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = WKWebViewConfiguration()
        // Every run starts clean: SuperSplat keeps preferences and session state in web storage,
        // and a leftover session from a previous run can open dialogs that block the load.
        configuration.websiteDataStore = .nonPersistent()
        schemeHandler = StudioSchemeHandler(app: options.dist, project: options.ply.deletingLastPathComponent())
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: StudioSchemeHandler.scheme)
        configuration.userContentController.add(self, name: "host")
        configuration.userContentController.addUserScript(
            WKUserScript(source: consoleBridge, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1000), configuration: configuration)
        webView.navigationDelegate = self
        webView.isInspectable = true

        window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SuperSplat spike"
        window.contentView = webView
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()

        Task {
            do {
                try await run()
                if !options.interactive { NSApp.terminate(nil) }
            } catch {
                log("FAILED: \(error)")
                try? await snapshot(to: options.out.appending(path: "failure.png"))
                exit(1)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: - Checks

    private func run() async throws {
        let name = options.ply.lastPathComponent
        let origin = "\(StudioSchemeHandler.scheme)://\(StudioSchemeHandler.host)"
        let plyURL = "\(origin)/\(StudioSchemeHandler.projectPrefix)\(name)"
        var components = URLComponents(string: "\(origin)/index.html")!
        components.queryItems = [URLQueryItem(name: "load", value: plyURL), URLQueryItem(name: "filename", value: name)]

        try await withCheckedThrowingContinuation { continuation in
            navigationFinished = continuation
            webView.load(URLRequest(url: components.url!))
        }

        let environment = try await js("""
            const info = { secureContext: window.isSecureContext, webgpu: !!navigator.gpu, userAgent: navigator.userAgent };
            if (navigator.gpu) {
              const adapter = await navigator.gpu.requestAdapter();
              info.adapter = adapter ? { vendor: adapter.info?.vendor, architecture: adapter.info?.architecture } : null;
            }
            return JSON.stringify(info);
            """)
        log("environment: \(environment)")

        let loaded = try await js("""
            const deadline = performance.now() + 300000;
            while (!(window.editor && window.editor.layers.list().length)) {
              if (performance.now() > deadline) throw new Error('timed out waiting for the PLY layer');
              await new Promise((r) => setTimeout(r, 250));
            }
            await window.editor.viewport.focus('scene');
            await window.editor.viewport.ready();
            const layer = window.editor.layers.list()[0];
            return JSON.stringify({ msSinceNavigation: Math.round(performance.now()), total: layer.total, shBands: layer.shBands });
            """)
        log("loaded: \(loaded)")

        let render = try await js("""
            const frames = 120;
            const start = performance.now();
            for (let i = 0; i < frames; i++) {
              await window.editor.viewport.setCamera({ azimuth: i * 3, elevation: 20 });
              await window.editor.viewport.ready();
            }
            return JSON.stringify({ frames, msPerFrame: +((performance.now() - start) / frames).toFixed(1) });
            """)
        log("orbit render (await each frame): \(render)")

        // The awaited loop above includes command-queue round trips; this one moves the camera
        // on every animation frame for 5 s and counts the frames the browser actually delivers.
        let animated = try await js("""
            const durationMs = 5000;
            let frames = 0;
            const start = performance.now();
            await new Promise((resolve) => {
              const step = (now) => {
                window.editor.viewport.setCamera({ azimuth: frames * 2, elevation: 20 });
                frames++;
                if (now - start < durationMs) requestAnimationFrame(step); else resolve();
              };
              requestAnimationFrame(step);
            });
            const seconds = (performance.now() - start) / 1000;
            return JSON.stringify({ frames, fps: +(frames / seconds).toFixed(1), devicePixelRatio: window.devicePixelRatio,
                                    canvas: [window.innerWidth * window.devicePixelRatio, window.innerHeight * window.devicePixelRatio] });
            """)
        log("orbit render (requestAnimationFrame): \(animated)")

        try await snapshot(to: options.out.appending(path: "snapshot.png"))

        let edit = try await js("""
            const id = window.editor.layers.list()[0].id;
            await window.editor.selection.byProperty(id, 'opacity', 0, 0.1);
            const selected = window.editor.layers.list()[0].selected;
            await window.editor.selection.delete(id);
            const after = window.editor.layers.list()[0];
            return JSON.stringify({ selected, total: after.total, deleted: after.deleted });
            """)
        log("edit (select opacity in [0, 0.1], delete): \(edit)")

        let exported = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            downloadFinished = continuation
            Task {
                do {
                    let result = try await js("""
                        return JSON.stringify(await window.editor.files.export({ format: 'ply', scope: 'visible_layers', filename: 'roundtrip.ply' }));
                        """)
                    log("export: \(result)")
                } catch {
                    downloadFinished?.resume(throwing: error)
                    downloadFinished = nil
                }
            }
        }
        let size = try exported.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        log("export written: \(exported.path()) (\(size / (1 << 20)) MiB)")
    }

    private func js(_ body: String) async throws -> String {
        let value = try await webView.callAsyncJavaScript(body, contentWorld: .page)
        return value.map { "\($0)" } ?? "null"
    }

    private func snapshot(to file: URL) async throws {
        let image = try await webView.takeSnapshot(configuration: nil)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: file)
        log("snapshot: \(file.path())")
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navigationFinished?.resume()
        navigationFinished = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFinished?.resume(throwing: error)
        navigationFinished = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        navigationFinished?.resume(throwing: error)
        navigationFinished = nil
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        (navigationAction.shouldPerformDownload ? .download : .allow, preferences)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        navigationResponse.canShowMIMEType ? .allow : .download
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
    ) async -> URL? {
        let destination = options.out.appending(path: suggestedFilename)
        try? FileManager.default.removeItem(at: destination)
        downloadDestination = destination
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let destination = downloadDestination { downloadFinished?.resume(returning: destination) }
        downloadFinished = nil
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloadFinished?.resume(throwing: error)
        downloadFinished = nil
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let level = body["level"] as? String,
              let text = body["text"] as? String
        else { return }
        print("[page:\(level)] \(text.prefix(500))")
        fflush(stdout)
    }
}

let options = Options.parse(CommandLine.arguments)
try FileManager.default.createDirectory(at: options.out, withIntermediateDirectories: true)
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let host = Host(options: options)
app.delegate = host
app.run()
