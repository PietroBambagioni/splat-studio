import Foundation

public enum ProjectError: Error, Equatable, LocalizedError {
    case notAProject(path: String)
    case alreadyExists(path: String)
    case unsupportedSchemaVersion(Int)
    case sourceExists(name: String)
    /// Neither a video nor a photo.
    case unsupportedSource(name: String)
    case missingSource(path: String)
    case noSources
    /// The steps passed to `run` are not a prefix of the pipeline in `StepID` order.
    case invalidStepOrder
    /// The pipeline is already running in this project.
    case pipelineBusy

    public var errorDescription: String? {
        switch self {
        case .notAProject(let path): "\(path) is not a project: it has no \(ProjectStore.manifestName)."
        case .alreadyExists(let path): "\(path) already holds a project."
        case .unsupportedSchemaVersion(let version):
            "The project was written by another version of Splat Studio, schema \(version)."
        case .sourceExists(let name): "The project already has a source named \(name)."
        case .unsupportedSource(let name): "\(name) is neither a video nor a photo."
        case .missingSource(let path): "\(path) is missing from the project folder."
        case .noSources: "The project has no sources: import a video or photos first."
        case .invalidStepOrder: "The steps to run are not in pipeline order."
        case .pipelineBusy: "The project is already running the pipeline or a training run."
        }
    }
}

/// A project folder: owns `project.json`, its only writer, and the step directories.
///
/// Manifest writes are atomic and happen before the in-memory copy changes, so the two never
/// disagree after a failed write.
public actor ProjectStore {
    public static let manifestName = "project.json"
    static let sourceDirectory = "source"
    static let temporaryMarker = ".tmp-"

    public nonisolated let root: URL
    public private(set) var manifest: ProjectManifest
    var isRunning = false

    private init(root: URL, manifest: ProjectManifest) {
        self.root = root
        self.manifest = manifest
    }

    /// Creates a project in `root`, which may exist but must not already hold a project.
    public static func create(at root: URL, name: String) throws -> ProjectStore {
        guard !FileManager.default.fileExists(atPath: path(root, manifestName)) else {
            throw ProjectError.alreadyExists(path: root.path(percentEncoded: false))
        }
        try FileManager.default.createDirectory(
            at: root.appending(path: sourceDirectory), withIntermediateDirectories: true)
        let manifest = ProjectManifest(name: name, createdAt: Date())
        try write(manifest, to: root)
        return ProjectStore(root: root, manifest: manifest)
    }

    /// Opens a project. Steps and training runs left `running` by a crash or force quit become
    /// `failed`, and leftover temporary step directories and imports are deleted.
    public static func open(at root: URL) throws -> ProjectStore {
        let url = root.appending(path: manifestName)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw ProjectError.notAProject(path: root.path(percentEncoded: false))
        }
        let data = try Data(contentsOf: url)
        struct Header: Decodable { let schemaVersion: Int }
        let version = try decoder().decode(Header.self, from: data).schemaVersion
        guard version == ProjectManifest.currentSchemaVersion else {
            throw ProjectError.unsupportedSchemaVersion(version)
        }
        var manifest = try decoder().decode(ProjectManifest.self, from: data)

        let interrupted = manifest.steps.filter { $0.value.status == .running }.keys
        if !interrupted.isEmpty {
            for id in interrupted {
                manifest.steps[id]?.status = .failed
                manifest.steps[id]?.error = "interrupted"
            }
            try write(manifest, to: root)
        }
        try failInterruptedRuns(in: root)
        for entry in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where entry.lastPathComponent.contains(temporaryMarker) {
            try FileManager.default.removeItem(at: entry)
        }
        return ProjectStore(root: root, manifest: manifest)
    }

    /// Copies a video or photo into `source/` (an APFS clone on the same volume) and records
    /// its size, modification time and SHA-256. Other files are refused: the frames step would fail
    /// on them at every run.
    @discardableResult
    public func importSource(at url: URL) throws -> SourceFile {
        guard !isRunning else { throw ProjectError.pipelineBusy }
        guard SourceKind(url) != nil else { throw ProjectError.unsupportedSource(name: url.lastPathComponent) }
        let relativePath = "\(Self.sourceDirectory)/\(url.lastPathComponent)"
        let destination = root.appending(path: relativePath)
        guard !manifest.sources.contains(where: { $0.path == relativePath }),
              !FileManager.default.fileExists(atPath: destination.path(percentEncoded: false))
        else {
            throw ProjectError.sourceExists(name: url.lastPathComponent)
        }
        // The frames step reads every file in `source/`, and copying and hashing a video can take minutes:
        // a crash meanwhile leaves a temporary file, which `open` deletes, not a source without its record.
        let copy = root.appending(path: "import" + Self.temporaryMarker + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: url, to: copy)
        let source = try Self.describe(copy, path: relativePath, reusing: nil)
        try FileManager.default.moveItem(at: copy, to: destination)
        do {
            try update { $0.sources.append(source) }
            return source
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Deletes a source's copy in `source/` and its record; the file it was imported from is not
    /// touched. The pipeline then starts again from the frames step.
    public func removeSource(path: String) throws {
        guard !isRunning else { throw ProjectError.pipelineBusy }
        guard manifest.sources.contains(where: { $0.path == path }) else { throw ProjectError.missingSource(path: path) }
        // The file goes first: the frames step reads every file in `source/`, so a file left behind
        // without its record would still be extracted.
        let url = root.appending(path: path)
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url)
        }
        try update { $0.sources.removeAll { $0.path == path } }
    }

    /// Checks every source against the manifest and returns the fingerprint of all sources.
    /// A file is hashed again only if its size or modification time changed, so a copy that
    /// only touched the date does not invalidate the pipeline.
    func refreshSources() throws -> String {
        guard !manifest.sources.isEmpty else { throw ProjectError.noSources }
        var refreshed: [SourceFile] = []
        for source in manifest.sources {
            let url = root.appending(path: source.path)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw ProjectError.missingSource(path: source.path)
            }
            refreshed.append(try Self.describe(url, path: source.path, reusing: source))
        }
        if refreshed != manifest.sources {
            try update { $0.sources = refreshed }
        }
        return try Fingerprint.of(refreshed.sorted { $0.path < $1.path }.map { [$0.path, $0.sha256] })
    }

    /// Applies a change to the manifest: written to disk first, then kept in memory.
    func update(_ change: (inout ProjectManifest) -> Void) throws {
        var updated = manifest
        change(&updated)
        try Self.write(updated, to: root)
        manifest = updated
    }

    private static func describe(_ url: URL, path: String, reusing previous: SourceFile?) throws -> SourceFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = values.fileSize, let modified = values.contentModificationDate else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path(percentEncoded: false)])
        }
        let modificationTime = modified.timeIntervalSince1970
        if let previous, previous.size == Int64(size), previous.modificationTime == modificationTime {
            return previous
        }
        return SourceFile(
            path: path, size: Int64(size), modificationTime: modificationTime,
            sha256: try Fingerprint.ofFile(at: url))
    }

    private static func write(_ manifest: ProjectManifest, to root: URL) throws {
        try encoder().encode(manifest).write(to: root.appending(path: manifestName), options: .atomic)
    }

    /// The first free name among `<yyyyMMdd-HHmmss>`, the local time of `date`, and the same with `-2`, `-3`…
    /// `claim` creates the file or folder with that name, and fails if it exists.
    static func claimName(for date: Date, _ claim: (String) throws -> Void) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let first = formatter.string(from: date)
        var name = first, attempt = 1
        while true {
            do {
                try claim(name)
                return name
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                attempt += 1
                name = "\(first)-\(attempt)"
            }
        }
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func path(_ root: URL, _ name: String) -> String {
        root.appending(path: name).path(percentEncoded: false)
    }
}
