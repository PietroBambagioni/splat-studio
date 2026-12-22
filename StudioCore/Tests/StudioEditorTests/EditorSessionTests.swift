import Foundation
import Testing
@testable import StudioEditor

/// A stand-in for the SuperSplat build: a page whose `window.editor` has no layers and whose export
/// returns without starting a download.
private func stubEditor(in folder: URL) throws -> URL {
    let dist = folder.appending(path: "dist")
    try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
    try """
        <!DOCTYPE html>
        <script>
        window.editor = {
          layers: { list: () => [] },
          on: () => {},
          files: { export: async () => {} },
        };
        </script>
        """.write(to: dist.appending(path: "index.html"), atomically: true, encoding: .utf8)
    return dist
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EditorSessionTests {
    @Test func anExportThatStartsNoDownloadFails() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "studioeditor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = EditorSession(superSplat: try stubEditor(in: folder), project: folder)
        try await session.open([])
        let destination = folder.appending(path: "export.ply")

        await #expect(throws: EditorError.exportNotStarted) {
            try await session.exportPLY(layer: 0, to: destination, startTimeout: .milliseconds(200))
        }
        // The failed export does not keep the session busy.
        await #expect(throws: EditorError.exportNotStarted) {
            try await session.exportPLY(layer: 0, to: destination, startTimeout: .milliseconds(200))
        }
    }
}
