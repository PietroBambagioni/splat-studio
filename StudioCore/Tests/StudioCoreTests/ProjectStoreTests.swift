import Foundation
import Testing
@testable import StudioCore

@Suite struct ProjectStoreTests {
    @Test func manifestSurvivesReopening() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let saved = await store.manifest

        let reopened = try await ProjectStore.open(at: sandbox.projectRoot).manifest
        #expect(reopened.schemaVersion == ProjectManifest.currentSchemaVersion)
        #expect(reopened.name == "Scene")
        // Exact equality: the modification time must survive the JSON round trip unchanged,
        // otherwise every open would hash the sources again.
        #expect(reopened.sources == saved.sources)
        #expect(reopened.sources.map(\.path) == ["source/capture.mov"])
    }

    @Test func createRefusesExistingProject() async throws {
        let sandbox = try Sandbox()
        _ = try await sandbox.makeProject()
        #expect(throws: ProjectError.alreadyExists(path: sandbox.projectRoot.path(percentEncoded: false))) {
            try ProjectStore.create(at: sandbox.projectRoot, name: "Again")
        }
    }

    @Test func openRejectsUnknownSchemaVersion() throws {
        let sandbox = try Sandbox()
        try FileManager.default.createDirectory(at: sandbox.projectRoot, withIntermediateDirectories: true)
        try write(#"{"schemaVersion": 99}"#, to: sandbox.projectRoot.appending(path: ProjectStore.manifestName))
        #expect(throws: ProjectError.unsupportedSchemaVersion(99)) {
            try ProjectStore.open(at: sandbox.projectRoot)
        }
    }

    @Test func importRefusesDuplicateSource() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        await #expect(throws: ProjectError.sourceExists(name: "capture.mov")) {
            try await store.importSource(at: sandbox.capture)
        }
    }

    @Test func importRefusesWhatIsNeitherVideoNorPhoto() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        // Drag and drop takes any file: the frames step would then fail on every run.
        for name in ["notes.txt", "scene.ply", "no-extension"] {
            let file = sandbox.folder.appending(path: name)
            try write("not media", to: file)
            await #expect(throws: ProjectError.unsupportedSource(name: name)) { try await store.importSource(at: file) }
        }
        #expect(await store.manifest.sources.map(\.path) == ["source/capture.mov"])
        let copied = try FileManager.default.contentsOfDirectory(atPath: sandbox.projectRoot.appending(path: "source").path(percentEncoded: false))
        #expect(copied == ["capture.mov"])
    }

    @Test func removeSourceDeletesTheCopyAndItsRecord() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        try await store.removeSource(path: "source/capture.mov")

        #expect(await store.manifest.sources.isEmpty)
        #expect(!FileManager.default.fileExists(
            atPath: sandbox.projectRoot.appending(path: "source/capture.mov").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: sandbox.capture.path(percentEncoded: false)))  // the original
        #expect(try await ProjectStore.open(at: sandbox.projectRoot).manifest.sources.isEmpty)
        await #expect(throws: ProjectError.missingSource(path: "source/capture.mov")) {
            try await store.removeSource(path: "source/capture.mov")
        }
    }

    @Test func removingASourceRerunsThePipeline() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let second = sandbox.folder.appending(path: "second.mov")
        try write("frames of another capture", to: second)
        try await store.importSource(at: second)
        try await store.run(pipeline(RunLog()))

        try await store.removeSource(path: "source/second.mov")
        #expect(try await store.run(pipeline(RunLog())) == StepID.allCases)
    }

    @Test func removeSourceWaitsForTheRunningJob() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let log = RunLog()
        let task = Task { try await store.run(pipeline(log, behaviors: [.frames: .waitForCancellation])) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while await !log.ran.contains(.frames) {
            #expect(ContinuousClock.now < deadline, "frames never started")
            try await Task.sleep(for: .milliseconds(5))
        }
        await #expect(throws: ProjectError.pipelineBusy) { try await store.removeSource(path: "source/capture.mov") }
        task.cancel()
        _ = await task.result
        #expect(await store.manifest.sources.count == 1)
    }
}
