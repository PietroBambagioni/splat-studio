import Foundation
import Testing
@testable import StudioCore

@Suite struct PipelineTests {
    @Test func secondRunSkipsEverything() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let log = RunLog()

        #expect(try await store.run(pipeline(log)) == StepID.allCases)
        #expect(try await store.run(pipeline(log)) == [])
        #expect(await log.ran == StepID.allCases)
        #expect(try read(sandbox.projectRoot.appending(path: "dataset/out.txt"))
            == "source>frames:a>blur:a>sfm:a>undistort:a")
        #expect(await store.manifest.steps.values.allSatisfy { $0.status == .done })
    }

    @Test func parameterChangeRerunsStepAndDownstream() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))

        #expect(try await store.run(pipeline(RunLog(), values: [.blur: "b"])) == [.blur, .sfm, .undistort])
        #expect(try read(sandbox.projectRoot.appending(path: "dataset/out.txt"))
            == "source>frames:a>blur:b>sfm:a>undistort:a")
        #expect(await store.manifest.steps[.blur]?.parameters == .object(["value": .string("b")]))
    }

    @Test func changedSourceContentRerunsEverything() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))

        try write("other frames", to: sandbox.projectRoot.appending(path: "source/capture.mov"))
        #expect(try await store.run(pipeline(RunLog())) == StepID.allCases)
    }

    @Test func touchedSourceRerunsNothing() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))
        let before = try #require(await store.manifest.sources.first)

        let source = sandbox.projectRoot.appending(path: "source/capture.mov")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: source.path(percentEncoded: false))
        #expect(try await store.run(pipeline(RunLog())) == [])

        let after = try #require(await store.manifest.sources.first)
        #expect(after.modificationTime != before.modificationTime)
        #expect(after.sha256 == before.sha256)
    }

    @Test func failureKeepsPreviousOutputAndInvalidatesDownstream() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))
        let blurOutput = sandbox.projectRoot.appending(path: "blur/out.txt")
        let previous = try read(blurOutput)

        await #expect(throws: FakeError()) {
            try await store.run(pipeline(RunLog(), values: [.blur: "b"], behaviors: [.blur: .fail]))
        }
        let steps = await store.manifest.steps
        #expect(steps[.blur]?.status == .failed)
        // The description the app shows, not the Swift value.
        #expect(steps[.blur]?.error == "fake failure")
        #expect(steps[.sfm] == nil && steps[.undistort] == nil)
        #expect(try read(blurOutput) == previous)
        #expect(try sandbox.temporaryEntries().isEmpty)

        // Back to the original parameters: blur reruns, and so does everything after it, even
        // though its fingerprint is the same as before the failed attempt.
        #expect(try await store.run(pipeline(RunLog())) == [.blur, .sfm, .undistort])
    }

    @Test func cancellationMarksStepFailedAndRerunSucceeds() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let log = RunLog()

        let task = Task { try await store.run(pipeline(log, behaviors: [.sfm: .waitForCancellation])) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while await !log.ran.contains(.sfm) {
            #expect(ContinuousClock.now < deadline, "sfm never started")
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let steps = await store.manifest.steps
        #expect(steps[.sfm]?.status == .failed)
        #expect(steps[.sfm]?.error == "cancelled")
        #expect(!FileManager.default.fileExists(atPath: sandbox.projectRoot.appending(path: "colmap").path(percentEncoded: false)))
        #expect(try sandbox.temporaryEntries().isEmpty)

        #expect(try await store.run(pipeline(RunLog())) == [.sfm, .undistort])
    }

    @Test func openRecoversInterruptedStep() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))
        // What a crash during sfm leaves behind: the step still `running`, a partial directory.
        try await store.update { $0.steps[.sfm]?.status = .running }
        let leftover = sandbox.projectRoot.appending(path: "colmap\(ProjectStore.temporaryMarker)crash")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: false)

        let reopened = try ProjectStore.open(at: sandbox.projectRoot)
        let sfm = await reopened.manifest.steps[.sfm]
        #expect(sfm?.status == .failed)
        #expect(sfm?.error == "interrupted")
        #expect(try sandbox.temporaryEntries().isEmpty)
        #expect(try await reopened.run(pipeline(RunLog())) == [.sfm, .undistort])
    }

    @Test func deletedOutputDirectoryRerunsStep() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))

        try FileManager.default.removeItem(at: sandbox.projectRoot.appending(path: "colmap"))
        #expect(try await store.run(pipeline(RunLog())) == [.sfm, .undistort])
    }

    @Test func missingSourceFails() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try FileManager.default.removeItem(at: sandbox.projectRoot.appending(path: "source/capture.mov"))
        await #expect(throws: ProjectError.missingSource(path: "source/capture.mov")) {
            try await store.run(pipeline(RunLog()))
        }
    }

    @Test func runWithoutSourcesFails() async throws {
        let sandbox = try Sandbox()
        let store = try ProjectStore.create(at: sandbox.projectRoot, name: "Empty")
        await #expect(throws: ProjectError.noSources) { try await store.run(pipeline(RunLog())) }
    }

    @Test func anotherToolBuildRerunsTheStepAndDownstream() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let colmap = ToolIdentity(version: "COLMAP 4.2.1", sha256: "a")
        try await store.run(pipeline(RunLog(), tools: [.sfm: colmap, .undistort: colmap]))

        #expect(try await store.run(pipeline(RunLog(), tools: [.sfm: colmap, .undistort: colmap])) == [])
        let rebuilt = ToolIdentity(version: "COLMAP 4.2.1", sha256: "b")
        #expect(try await store.run(pipeline(RunLog(), tools: [.sfm: rebuilt, .undistort: rebuilt])) == [.sfm, .undistort])
        let upgraded = ToolIdentity(version: "COLMAP 4.3.0", sha256: "b")
        #expect(try await store.run(pipeline(RunLog(), tools: [.sfm: upgraded, .undistort: rebuilt])) == [.sfm, .undistort])
    }

    @Test func recordsFromBeforeToolsAreKeptForTheBuildThatMadeThem() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))  // as projects were run before tools were recorded
        let before = await store.manifest.steps

        let pinned = ToolIdentity(version: "COLMAP 4.2.1", sha256: try #require(ToolIdentity.buildsBeforeRecording.first))
        let tools: [StepID: ToolIdentity] = [.sfm: pinned, .undistort: pinned]
        #expect(try await store.run(pipeline(RunLog(), tools: tools)) == [])
        let after = await store.manifest.steps
        #expect(after[.frames] == before[.frames] && after[.blur] == before[.blur])
        #expect(after[.sfm]?.fingerprint != before[.sfm]?.fingerprint)
        #expect(after[.undistort]?.fingerprint != before[.undistort]?.fingerprint)
        #expect(after[.sfm]?.finishedAt == before[.sfm]?.finishedAt)
        #expect(try await store.run(pipeline(RunLog(), tools: tools)) == [])
    }

    @Test func recordsFromBeforeToolsRerunWithAnotherBuild() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))
        let upgraded = ToolIdentity(version: "COLMAP 4.3.0", sha256: "not the pinned build")
        #expect(try await store.run(pipeline(RunLog(), tools: [.sfm: upgraded, .undistort: upgraded])) == [.sfm, .undistort])
    }

    @Test func stepsWithoutAToolKeepTheFingerprintTheyHadBeforeTools() async throws {
        // The fingerprint before tools were recorded: changing it would recompute every project.
        struct Input: Encodable {
            let step: StepID
            let version: Int
            let parameters: JSONValue
            let upstream: String
        }
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.run(pipeline(RunLog()))
        let source = try #require(await store.manifest.sources.first)
        let sources = try Fingerprint.of([[source.path, source.sha256]])
        let frames = try Fingerprint.of(
            Input(step: .frames, version: 1, parameters: .object(["value": .string("a")]), upstream: sources))
        #expect(await store.manifest.steps[.frames]?.fingerprint == frames)
    }

    @Test func stepsMustBeAPipelinePrefix() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let steps = pipeline(RunLog())
        await #expect(throws: ProjectError.invalidStepOrder) { try await store.run([steps[1]]) }
        #expect(try await store.run(Array(steps.prefix(2))) == [.frames, .blur])
    }
}
