import Foundation
import Testing
@testable import StudioEditor

struct ByteRangeTests {
    @Test(arguments: [
        (nil, 1000, ByteRange.whole),
        ("bytes=0-0", 1000, .partial(0...0)),
        ("bytes=0-", 1000, .partial(0...999)),
        ("bytes=500-1200", 800, .partial(500...799)),
        ("bytes=-100", 1000, .partial(900...999)),
        ("bytes=-5000", 1000, .partial(0...999)),
        ("bytes=1000-", 1000, .unsatisfiable),
        ("bytes=0-0", 0, .unsatisfiable),
        ("bytes=5-2", 1000, .unsatisfiable),
        ("bytes=0-1,5-6", 1000, .whole),
        ("bytes=a-b", 1000, .whole),
        ("items=0-1", 1000, .whole),
    ] as [(String?, Int, ByteRange)])
    func parsesSingleRanges(header: String?, size: Int, expected: ByteRange) {
        #expect(ByteRange(header: header, size: size) == expected)
    }
}

struct SchemeHandlerTests {
    let app = URL(filePath: "/tmp/editor/app", directoryHint: .isDirectory)
    let project = URL(filePath: "/tmp/editor/My Scene", directoryHint: .isDirectory)

    @Test func appPathsResolveInTheBuildAndTheRootIsTheIndex() {
        #expect(file("studio://app/index.js") == app.appending(path: "index.js"))
        #expect(file("studio://app/static/lib/a.wasm") == app.appending(path: "static/lib/a.wasm"))
        #expect(file("studio://app/") == app.appending(path: "index.html"))
        #expect(file("studio://app") == app.appending(path: "index.html"))
    }

    @Test func projectPathsResolveInTheProject() {
        #expect(file("studio://app/project/runs/20261210-191236/export_30000.ply")
            == project.appending(path: "runs/20261210-191236/export_30000.ply"))
        #expect(file("studio://app/project/edits/a%20b.ply") == project.appending(path: "edits/a b.ply"))
    }

    @Test func pathsOutsideTheRootsAndOtherHostsAreRejected() {
        #expect(file("studio://app/../secret") == nil)
        #expect(file("studio://app/project/../../etc/passwd") == nil)
        #expect(file("studio://app/project/%2E%2E/other/file.ply") == nil)
        #expect(file("studio://app/projectile/x") == app.appending(path: "projectile/x"))
        #expect(file("studio://other/index.html") == nil)
    }

    @Test func pageURLLoadsEachFileAsALayer() throws {
        let url = EditorSchemeHandler.pageURL(loading: [
            .init(path: "runs/a b/export_7000.ply", name: "a.ply"), .init(path: "edits/x.ply", name: "b.ply"),
        ])
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.absoluteString.hasPrefix("studio://app/index.html?"))
        #expect(items.filter { $0.name == "load" }.map(\.value) == [
            "studio://app/project/runs/a%20b/export_7000.ply", "studio://app/project/edits/x.ply",
        ])
        #expect(items.filter { $0.name == "filename" }.map(\.value) == ["a.ply", "b.ply"])
        // Each load URL resolves back to its file.
        #expect(items.first.flatMap { $0.value.flatMap(URL.init(string:)) }.flatMap {
            EditorSchemeHandler.file(for: $0, app: app, project: project)
        } == project.appending(path: "runs/a b/export_7000.ply"))
    }

    private func file(_ string: String) -> URL? {
        EditorSchemeHandler.file(for: URL(string: string)!, app: app, project: project)
    }
}
