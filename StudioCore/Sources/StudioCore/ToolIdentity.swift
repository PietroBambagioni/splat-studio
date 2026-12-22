import Foundation
import Synchronization

/// The build of an external tool a step runs. It is part of the step's fingerprint: another build
/// can give another output from the same input, and outputs made by one would otherwise look current.
public struct ToolIdentity: Codable, Equatable, Sendable {
    /// The tool's own version line, e.g. "COLMAP 4.2.1 (Commit Unknown on Unknown without GPU support, std hash maps)".
    public var version: String
    /// SHA-256 over the executable and the libraries that hold the tool's code.
    public var sha256: String

    public init(version: String, sha256: String) {
        self.version = version
        self.sha256 = sha256
    }

    /// Builds that made the outputs recorded before tools entered the fingerprints: COLMAP 4.2.1_5
    /// from Homebrew, pinned since 2026-12-09 and the only build used until then. Steps recorded
    /// that way are taken as made by the installed build when it is one of these, instead of being
    /// computed again (see `DECISIONS.md`).
    static let buildsBeforeRecording: Set<String> = [
        "d43de11c8e086a4cfab4d4c3e2d787e1414ac8172493412d93f23494ef29a488",  // Cellar/colmap/4.2.1_5
    ]

    /// COLMAP's identity: the line `colmap version` prints, and a digest of the executable and of the
    /// `libcolmap*` libraries in the `lib` folder beside its `bin` folder, symlinks resolved. Homebrew's
    /// `colmap` is a launcher of 690 KB; the code is in those libraries. The libraries of other formulae
    /// it links (Ceres, Boost, Qt…) are left out: they upgrade with unrelated tools, and each such
    /// upgrade would rerun SfM.
    static func colmap(_ executable: URL) async throws -> ToolIdentity {
        let resolved = executable.resolvingSymlinksInPath()
        let lib = resolved.deletingLastPathComponent().deletingLastPathComponent().appending(path: "lib")
        let libraries = ((try? FileManager.default.contentsOfDirectory(atPath: lib.path(percentEncoded: false))) ?? [])
            .filter { $0.hasPrefix("libcolmap") && $0.hasSuffix(".dylib") }
            .sorted()
        let files = [(resolved.lastPathComponent, resolved)] + libraries.map { ($0, lib.appending(path: $0)) }
        let digest = try Fingerprint.of(files.map { [$0.0, try Fingerprint.ofFile(at: $0.1)] })
        return ToolIdentity(version: try await colmapVersion(executable), sha256: digest)
    }

    /// The first line of `colmap version` that starts with "COLMAP ".
    private static func colmapVersion(_ executable: URL) async throws -> String {
        let log = FileManager.default.temporaryDirectory.appending(path: "colmap-version-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let version = Mutex<String?>(nil)
        try await ToolRunner.run(executable, arguments: ["version"], log: log) { line in
            version.withLock { if $0 == nil, line.hasPrefix("COLMAP ") { $0 = line } }
        }
        guard let line = version.withLock({ $0 }) else { throw ToolError.unknownVersion(tool: executable.lastPathComponent) }
        return line
    }
}
