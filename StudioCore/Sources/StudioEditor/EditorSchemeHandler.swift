import Foundation
import UniformTypeIdentifiers
import WebKit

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

/// A project file to open as a layer. `path` is relative to the project folder; `name` is the
/// layer's name and keeps the file's extension, which tells SuperSplat the format.
public struct EditorFile: Equatable, Sendable {
    public var path: String
    public var name: String

    public init(path: String, name: String) {
        self.path = path
        self.name = name
    }
}

/// Serves `studio://app/project/<path>` from the project folder and every other
/// `studio://app/<path>` from the SuperSplat build. Both live under one origin: a fetch from the
/// page to another host of the scheme is cross-origin and WebKit blocks it. Supports single byte
/// ranges, so SuperSplat reads large files in ranges; files are read off the main actor in chunks.
@MainActor
public final class EditorSchemeHandler: NSObject, WKURLSchemeHandler {
    public nonisolated static let scheme = "studio"
    nonisolated static let host = "app"
    nonisolated static let projectPrefix = "project/"
    nonisolated private static let chunkSize = 8 << 20

    private let app: URL
    private let project: URL
    // Keyed by task identity plus a per-request token: WebKit stops and frees tasks (SuperSplat
    // aborts its range probe right after the headers), and a new task can reuse the freed
    // address. The token keeps a stopped request's reader from feeding the new request.
    private var active: [ObjectIdentifier: (token: Int, task: any WKURLSchemeTask)] = [:]
    private var nextToken = 0

    /// Serves the SuperSplat build in `app` and the project in `project`.
    public init(app: URL, project: URL) {
        self.app = app
        self.project = project
    }

    /// The editor page, opening `files` from the project as layers when it loads.
    public nonisolated static func pageURL(loading files: [EditorFile]) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = "/index.html"
        let base = URL(string: "\(scheme)://\(host)/\(projectPrefix)")!
        components.queryItems = files.flatMap { file in
            [URLQueryItem(name: "load", value: base.appending(path: file.path).absoluteString),
             URLQueryItem(name: "filename", value: file.name)]
        }
        return components.url!
    }

    /// The file a request asks for, or nil if it is not under the build or the project.
    nonisolated static func file(for url: URL, app: URL, project: URL) -> URL? {
        guard url.scheme == scheme, url.host() == host else { return nil }
        var relative = String((url.path().removingPercentEncoding ?? "").trimmingPrefix("/"))
        let root: URL
        if relative.hasPrefix(projectPrefix) {
            root = project
            relative.removeFirst(projectPrefix.count)
        } else {
            root = app
        }
        let file = root.appending(path: relative.isEmpty ? "index.html" : relative).standardizedFileURL
        let rootComponents = root.standardizedFileURL.pathComponents
        guard file.pathComponents.count > rootComponents.count,
              Array(file.pathComponents.prefix(rootComponents.count)) == rootComponents
        else { return nil }
        return file
    }

    public func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        guard let file = Self.file(for: url, app: app, project: project),
              let handle = try? FileHandle(forReadingFrom: file),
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

    public func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active[ObjectIdentifier(task)] = nil
    }

    /// Hands a chunk to the task if its request still runs; returns whether to keep reading.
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
}
