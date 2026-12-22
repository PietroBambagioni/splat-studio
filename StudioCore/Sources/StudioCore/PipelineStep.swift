import Foundation

/// One step of the pipeline.
public protocol PipelineStep: Sendable {
    associatedtype Parameters: Codable & Sendable

    var id: StepID { get }
    /// Bump when a change to the implementation changes its output, so existing results are
    /// recomputed.
    var version: Int { get }
    var parameters: Parameters { get }

    /// Reads `input` and writes the step's whole output into `output`, which exists and is
    /// empty. Runs off the project's actor. Must honor task cancellation by throwing.
    @concurrent func run(input: URL, output: URL, progress: StepReporter) async throws

    /// The build of the external tool the step runs, nil if it runs none. It enters the step's
    /// fingerprint, so outputs made by another build are computed again.
    func toolIdentity() async throws -> ToolIdentity?
}

extension PipelineStep {
    public func toolIdentity() async throws -> ToolIdentity? { nil }
}

/// What a running step is doing, for the UI.
public struct StepProgress: Equatable, Sendable {
    public var step: StepID
    /// The current stage, e.g. "Matching features".
    public var stage: String
    /// Share of the stage done, 0-1; nil when the stage gives no count.
    public var fraction: Double?
}

/// Handed to a running step to report its progress. Callable from any thread.
public struct StepReporter: Sendable {
    private let report: @Sendable (_ stage: String, _ fraction: Double?) -> Void

    public init(_ report: @escaping @Sendable (_ stage: String, _ fraction: Double?) -> Void) {
        self.report = report
    }

    public static let ignored = StepReporter { _, _ in }

    public func callAsFunction(_ stage: String, fraction: Double? = nil) {
        report(stage, fraction.map { min(max($0, 0), 1) })
    }
}
