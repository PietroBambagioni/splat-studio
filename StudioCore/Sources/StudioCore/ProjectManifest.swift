import Foundation

/// Contents of `project.json`.
public struct ProjectManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var name: String
    public var createdAt: Date
    public var sources: [SourceFile]
    /// Last execution of each step. A step with no record has never run, or was invalidated
    /// because a step before it started again.
    public var steps: [StepID: StepRecord]

    init(name: String, createdAt: Date) {
        self.schemaVersion = Self.currentSchemaVersion
        self.name = name
        self.createdAt = createdAt
        self.sources = []
        self.steps = [:]
    }
}

/// An imported video or photo, copied into the project's `source/` folder.
public struct SourceFile: Codable, Equatable, Sendable {
    /// Path relative to the project root, e.g. `source/IMG_1992.MOV`.
    public var path: String
    public var size: Int64
    /// Seconds since 1970, kept as a number rather than a date string: it must survive the
    /// JSON round trip exactly to be compared with the file system's value.
    public var modificationTime: Double
    /// SHA-256 of the contents. Recomputed only when size or modification time change.
    public var sha256: String
}

/// The pipeline steps, in execution order. Each step reads the previous step's directory
/// (the first reads `source/`) and owns one output directory.
public enum StepID: String, Codable, CaseIterable, CodingKeyRepresentable, Sendable {
    case frames
    case blur
    case sfm
    case undistort

    public var directoryName: String {
        switch self {
        case .frames: "frames"
        case .blur: "blur"
        case .sfm: "colmap"
        case .undistort: "dataset"
        }
    }
}

public struct StepRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case running
        case done
        case failed
    }

    public var status: Status
    /// Fingerprint of the inputs of this execution: step, implementation version, parameters
    /// and the fingerprint of the step before it (or of the sources).
    public var fingerprint: String
    public var parameters: JSONValue
    public var startedAt: Date
    public var finishedAt: Date?
    public var error: String?
}
