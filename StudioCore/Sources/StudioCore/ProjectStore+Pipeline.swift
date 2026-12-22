import Darwin
import Foundation

extension ProjectStore {
    /// Runs `steps` in order, skipping each step whose last execution is `done` with the same
    /// fingerprint and whose output directory still exists. `steps` must be a prefix of the
    /// pipeline in `StepID` order. Returns the steps that actually ran. `progress` is called from
    /// any thread while a step runs.
    ///
    /// A step that fails or is cancelled is recorded as `failed`, its partial output is deleted
    /// and the previous output, if any, stays in place; the error is rethrown.
    @discardableResult
    public func run(
        _ steps: [any PipelineStep], progress: @escaping @Sendable (StepProgress) -> Void = { _ in }
    ) async throws -> [StepID] {
        guard steps.map(\.id) == Array(StepID.allCases.prefix(steps.count)) else {
            throw ProjectError.invalidStepOrder
        }
        guard !isRunning else { throw ProjectError.pipelineBusy }
        isRunning = true
        defer { isRunning = false }

        var upstream = try refreshSources()
        // The same chain as fingerprints were computed before tools entered them.
        var legacyUpstream = upstream
        var input = root.appending(path: Self.sourceDirectory)
        var executed: [StepID] = []
        for step in steps {
            let parameters = try JSONValue(encoding: step.parameters)
            let tool = try await step.toolIdentity()
            let fingerprint = try Fingerprint.of(StepFingerprintInput(
                step: step.id, version: step.version, parameters: parameters, upstream: upstream, tool: tool))
            let legacy = try Fingerprint.of(StepFingerprintInput(
                step: step.id, version: step.version, parameters: parameters, upstream: legacyUpstream, tool: nil))
            if let tool, ToolIdentity.buildsBeforeRecording.contains(tool.sha256),
               let record = manifest.steps[step.id], record.status == .done, record.fingerprint == legacy {
                // Recorded before tools entered the fingerprint, by the only build used until then.
                try update { $0.steps[step.id]?.fingerprint = fingerprint }
            }
            let output = root.appending(path: step.id.directoryName)
            if !isUpToDate(step.id, fingerprint: fingerprint, output: output) {
                let reporter = StepReporter { [id = step.id] in progress(StepProgress(step: id, stage: $0, fraction: $1)) }
                try await execute(
                    step, parameters: parameters, fingerprint: fingerprint, input: input, output: output, progress: reporter)
                executed.append(step.id)
            }
            upstream = fingerprint
            legacyUpstream = legacy
            input = output
        }
        return executed
    }

    private func execute(
        _ step: some PipelineStep, parameters: JSONValue, fingerprint: String, input: URL, output: URL,
        progress: StepReporter
    ) async throws {
        // The steps after this one were computed from the output about to be replaced. Their
        // fingerprints alone would not notice: a step rerun with the same inputs can produce a
        // different output (COLMAP's RANSAC), so they are invalidated explicitly.
        let downstream = StepID.allCases.drop { $0 != step.id }.dropFirst()
        try update {
            for id in downstream { $0.steps[id] = nil }
            $0.steps[step.id] = StepRecord(
                status: .running, fingerprint: fingerprint, parameters: parameters, startedAt: Date())
        }

        let temporary = root.appending(path: step.id.directoryName + Self.temporaryMarker + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
            try await step.run(input: input, output: temporary, progress: progress)
            try Task.checkCancellation()
            try Self.replace(output, with: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            // Shown in the app: the error's own description when it has one.
            let message = error is CancellationError
                ? "cancelled" : (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            try? update {
                $0.steps[step.id]?.status = .failed
                $0.steps[step.id]?.finishedAt = Date()
                $0.steps[step.id]?.error = message
            }
            throw error
        }
        try update {
            $0.steps[step.id]?.status = .done
            $0.steps[step.id]?.finishedAt = Date()
        }
        // After a swap, `temporary` holds the previous output. If deleting it fails, the next
        // `open` removes it.
        try? FileManager.default.removeItem(at: temporary)
    }

    private func isUpToDate(_ id: StepID, fingerprint: String, output: URL) -> Bool {
        guard let record = manifest.steps[id], record.status == .done, record.fingerprint == fingerprint else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: output.path(percentEncoded: false), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Moves `temporary` to `output` in one atomic operation. If `output` exists, the two are
    /// swapped (APFS `RENAME_SWAP`) and `temporary` is left holding the previous contents.
    private static func replace(_ output: URL, with temporary: URL) throws {
        let outputPath = output.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: outputPath) else {
            try FileManager.default.moveItem(at: temporary, to: output)
            return
        }
        guard renamex_np(temporary.path(percentEncoded: false), outputPath, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

private struct StepFingerprintInput: Encodable {
    let step: StepID
    let version: Int
    let parameters: JSONValue
    let upstream: String
    /// Left out of the JSON when nil, so steps that run no tool keep the fingerprints they had
    /// before tools were recorded.
    let tool: ToolIdentity?
}

extension StepRecord {
    init(status: Status, fingerprint: String, parameters: JSONValue, startedAt: Date) {
        self.init(
            status: status, fingerprint: fingerprint, parameters: parameters, startedAt: startedAt,
            finishedAt: nil, error: nil)
    }
}
