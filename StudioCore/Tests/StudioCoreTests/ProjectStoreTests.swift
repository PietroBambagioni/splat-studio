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
}
