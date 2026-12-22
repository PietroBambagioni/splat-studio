import Foundation
@testable import StudioCore

/// Records which steps ran, in order.
actor RunLog {
    private(set) var ran: [StepID] = []

    func record(_ id: StepID) { ran.append(id) }
}

struct FakeError: Error, Equatable, LocalizedError {
    var errorDescription: String? { "fake failure" }
}

/// A step that appends `<id>:<value>` to its input's `out.txt` and writes the result to its
/// output, so the final output shows which parameters every step ran with.
struct FakeStep: PipelineStep {
    enum Behavior: Sendable {
        case succeed
        case fail
        case waitForCancellation
    }

    struct Parameters: Codable, Sendable {
        var value: String
    }

    let id: StepID
    var version = 1
    var parameters: Parameters
    var behavior: Behavior
    let log: RunLog
    var tool: ToolIdentity?

    func toolIdentity() async throws -> ToolIdentity? { tool }

    @concurrent func run(input: URL, output: URL, progress: StepReporter) async throws {
        await log.record(id)
        try write("partial", to: output.appending(path: "partial.txt"))
        switch behavior {
        case .succeed:
            let upstream = (try? String(contentsOf: input.appending(path: "out.txt"), encoding: .utf8)) ?? "source"
            try write("\(upstream)>\(id.rawValue):\(parameters.value)", to: output.appending(path: "out.txt"))
        case .fail:
            throw FakeError()
        case .waitForCancellation:
            while true { try await Task.sleep(for: .milliseconds(5)) }
        }
    }
}

/// The whole pipeline made of fake steps; every step uses value "a" and runs no tool unless overridden.
func pipeline(
    _ log: RunLog, values: [StepID: String] = [:], behaviors: [StepID: FakeStep.Behavior] = [:],
    tools: [StepID: ToolIdentity] = [:]
) -> [any PipelineStep] {
    StepID.allCases.map {
        FakeStep(
            id: $0, parameters: .init(value: values[$0] ?? "a"), behavior: behaviors[$0] ?? .succeed, log: log,
            tool: tools[$0])
    }
}

func write(_ text: String, to url: URL) throws {
    try text.write(to: url, atomically: true, encoding: .utf8)
}

func read(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

/// A temporary folder holding a capture file, an empty `sources/` directory for running steps
/// directly, and the path of a project directory (not created).
struct Sandbox: ~Copyable {
    let folder: URL
    let capture: URL
    let sources: URL
    let projectRoot: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "studiocore-\(UUID().uuidString)")
        capture = folder.appending(path: "capture.mov")
        sources = folder.appending(path: "sources")
        projectRoot = folder.appending(path: "Scene")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try write("frames of a capture", to: capture)
    }

    /// A project with the capture imported.
    func makeProject() async throws -> ProjectStore {
        let store = try ProjectStore.create(at: projectRoot, name: "Scene")
        try await store.importSource(at: capture)
        return store
    }

    func temporaryEntries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: projectRoot.path(percentEncoded: false))
            .filter { $0.contains(ProjectStore.temporaryMarker) }
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }
}
