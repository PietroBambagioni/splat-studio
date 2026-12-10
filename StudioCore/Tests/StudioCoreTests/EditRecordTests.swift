import Foundation
import Testing
@testable import StudioCore

/// A binary PLY header announcing `count` vertices, followed by their bytes.
private func writePLY(count: Int, to url: URL) throws {
    let header = "ply\nformat binary_little_endian 1.0\ncomment Exported from SuperSplat\nelement vertex \(count)\nproperty float x\nend_header\n"
    try (Data(header.utf8) + Data(count: count * 4)).write(to: url)
}

struct EditRecordTests {
    @Test func savingMovesThePLYIntoEditsAndRecordsWhereItCameFrom() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let exported = sandbox.folder.appending(path: "export.ply")
        try writePLY(count: 3, to: exported)

        let id = try await store.saveEdit(exported, source: .run(folder: "20261210-191236", step: 30_000))

        #expect(id.wholeMatch(of: /\d{8}-\d{6}/) != nil)
        #expect(!FileManager.default.fileExists(atPath: exported.path(percentEncoded: false)))
        let edits = try store.edits()
        #expect(edits.map(\.id) == [id])
        let edit = try #require(edits.first)
        #expect(edit.record.source == .run(folder: "20261210-191236", step: 30_000))
        #expect(edit.record.splatCount == 3)
        #expect(edit.file == sandbox.projectRoot.appending(path: "edits/\(id).ply"))
        #expect(FileManager.default.fileExists(atPath: edit.file.path(percentEncoded: false)))
    }

    @Test func editsSavedInTheSameSecondGetDistinctIdsNewestFirst() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        var ids: [String] = []
        for index in 0..<3 {
            let exported = sandbox.folder.appending(path: "export-\(index).ply")
            try writePLY(count: index + 1, to: exported)
            ids.append(try await store.saveEdit(exported, source: index == 0 ? .run(folder: "r", step: 5) : .edit(id: ids[0])))
        }

        #expect(Set(ids).count == 3)
        let edits = try store.edits()
        #expect(edits.map(\.record.splatCount) == [3, 2, 1])
        #expect(edits.last?.record.source == .run(folder: "r", step: 5))
        #expect(edits.first?.record.source == .edit(id: ids[0]))
    }

    @Test func aFileThatIsNotAPLYIsRejectedAndLeftInPlace() async throws {
        let sandbox = try Sandbox()
        let store = try await sandbox.makeProject()
        let exported = sandbox.folder.appending(path: "export.ply")
        try write("not a ply", to: exported)

        await #expect(throws: EditError.notAPLY) {
            try await store.saveEdit(exported, source: .run(folder: "r", step: 5))
        }
        #expect(FileManager.default.fileExists(atPath: exported.path(percentEncoded: false)))
        #expect(try store.edits().isEmpty)
    }
}
