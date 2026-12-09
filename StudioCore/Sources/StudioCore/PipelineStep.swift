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
    @concurrent func run(input: URL, output: URL) async throws
}
