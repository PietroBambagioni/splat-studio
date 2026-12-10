import AppKit
import Foundation
import Testing
@testable import StudioEditor

/// The M5 "Verify" checks against a real SuperSplat build in a web view, in a window on screen
/// (WebKit throttles the rendering of hidden pages). Enable with
/// `STUDIOCORE_SUPERSPLAT_DIST=<supersplat-v3.10.2>/dist`. With `STUDIOCORE_EDITOR_PLY=<trained.ply>`
/// the suite also measures the frame rate on that scene.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_SUPERSPLAT_DIST"] != nil), .serialized,
       .timeLimit(.minutes(5)))
struct RealEditorCheck {
    let dist = URL(filePath: ProcessInfo.processInfo.environment["STUDIOCORE_SUPERSPLAT_DIST"] ?? "/")

    @Test func aRoundTripWithoutEditsIsBitExact() async throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try PLYColumns(url: project.appending(path: "scene.ply"))

        let exported = try await withSession(project: project) { session in
            let layer = try #require(try await session.open([EditorFile(path: "scene.ply", name: "scene.ply")]).first)
            let url = project.appending(path: "export.ply")
            try await session.exportPLY(layer: layer.id, to: url)
            return try PLYColumns(url: url)
        }

        // SuperSplat writes the splats in another order: pair them by exact position.
        #expect(exported.count == source.count)
        let rows = Dictionary(uniqueKeysWithValues: (0..<source.count).map { (source.positionBits($0), $0) })
        let order = (0..<exported.count).compactMap { rows[exported.positionBits($0)] }
        try #require(order.count == source.count, "positions changed")
        for name in source.names where name != "opacity" {
            let same = exported.columns[name].map { column in
                column.indices.allSatisfy { column[$0].bitPattern == source.columns[name]![order[$0]].bitPattern }
            }
            #expect(same == true, "\(name) changed")
        }
        let opacity = exported.columns["opacity"].map { column in
            column.indices.map { abs(column[$0] - source.columns["opacity"]![order[$0]]) }.max() ?? 0
        }
        #expect((opacity ?? .infinity) <= 4e-4)
    }

    @Test func deletingTranslucentSplatsLeavesTheRest() async throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try PLYColumns(url: project.appending(path: "scene.ply"))
        let translucent = source.columns["opacity"]!.filter { 1 / (1 + exp(-$0)) < 0.1 }.count

        let exported = try await withSession(project: project) { session in
            let layer = try #require(try await session.open([EditorFile(path: "scene.ply", name: "scene.ply")]).first)
            try await session.call(
                "await window.editor.selection.byProperty(id, 'opacity', 0, 0.1); await window.editor.selection.delete(id);",
                arguments: ["id": layer.id])
            let url = project.appending(path: "export.ply")
            try await session.exportPLY(layer: layer.id, to: url)
            return try PLYColumns(url: url)
        }

        #expect(translucent > 0)
        #expect(exported.count == source.count - translucent)
    }

    /// Selecting and showing or hiding layers (all an A/B comparison does) leave nothing to save.
    @Test func onlyChangesToTheSplatsAreUnsavedEdits() async throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project) }

        try await withSession(project: project) { session in
            let layer = try #require(try await session.open([EditorFile(path: "scene.ply", name: "scene.ply")]).first)
            #expect(try await !session.hasUnsavedEdits())
            try await session.call(
                """
                await window.editor.selection.byProperty(id, 'opacity', 0, 0.1);
                window.editor.layers.setVisible(id, false);
                window.editor.layers.setVisible(id, true);
                """,
                arguments: ["id": layer.id])
            #expect(try await !session.hasUnsavedEdits())
            try await session.call("await window.editor.selection.delete(id);", arguments: ["id": layer.id])
            #expect(try await session.hasUnsavedEdits())
            try await session.markSaved()
            #expect(try await !session.hasUnsavedEdits())
        }
    }

    /// SuperSplat's File menu ends in a download the app did not ask for: it goes where
    /// `chooseDestination` says, replacing a file already there.
    @Test func aDownloadSuperSplatStartsGoesWhereTheAppChooses() async throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let count = try PLYColumns(url: project.appending(path: "scene.ply")).count
        let destination = project.appending(path: "chosen.ply")
        try Data("old".utf8).write(to: destination)

        let (suggested, ended) = try await withSession(project: project) { session in
            let layer = try #require(try await session.open([EditorFile(path: "scene.ply", name: "scene.ply")]).first)
            var suggested: String?
            session.chooseDestination = { name in
                suggested = name
                return destination
            }
            let ended = await withCheckedContinuation { (continuation: CheckedContinuation<(URL, String?), Never>) in
                session.downloadEnded = { url, error in continuation.resume(returning: (url, error.map { "\($0)" })) }
                Task {
                    _ = try await session.call(
                        "await window.editor.files.export({ format: 'ply', scope: 'layer', layer: id, filename: 'menu.ply' })",
                        arguments: ["id": layer.id])
                }
            }
            return (suggested, ended)
        }

        #expect(suggested == "menu.ply")
        #expect(ended.0 == destination)
        #expect(ended.1 == nil)
        #expect(try PLYColumns(url: destination).count == count)
    }

    /// The scheme handler's task race showed up only on some runs of the spike.
    @Test func loadAndExportSurviveFiveFreshSessions() async throws {
        let project = try makeProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let count = try PLYColumns(url: project.appending(path: "scene.ply")).count

        for attempt in 1...5 {
            let exported = try await withSession(project: project) { session in
                let layer = try #require(try await session.open([EditorFile(path: "scene.ply", name: "scene.ply")]).first)
                let url = project.appending(path: "export-\(attempt).ply")
                try await session.exportPLY(layer: layer.id, to: url)
                return try PLYColumns(url: url).count
            }
            #expect(exported == count, "attempt \(attempt)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_EDITOR_PLY"] != nil))
    func frameRateOnATrainedScene() async throws {
        let ply = URL(filePath: ProcessInfo.processInfo.environment["STUDIOCORE_EDITOR_PLY"]!)
        let result = try await withSession(project: ply.deletingLastPathComponent()) { session in
            let start = ContinuousClock.now
            let layers = try await session.open([EditorFile(path: ply.lastPathComponent, name: ply.lastPathComponent)])
            let loaded = ContinuousClock.now - start
            // WebKit draws no frames for a page it considers hidden. Nothing runs `NSApp.run()` in
            // the test process, so the window server's events, which report the window visible,
            // wait in the queue until taken. Only AppKit's own: the process exited when mouse
            // events over the window went through.
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while session.webView.window?.occlusionState.contains(.visible) != true, clock.now < deadline {
                while let event = NSApp.nextEvent(matching: .appKitDefined, until: .distantPast, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(session.webView.window?.occlusionState.contains(.visible) == true,
                         "The check window must be on screen to count frames.")
            // A timer ends the count, so it ends even if frames stop.
            let fps = try await session.call("""
                await window.editor.viewport.focus('scene');
                let frames = 0;
                let done = false;
                const begin = performance.now();
                const step = () => {
                  if (done) return;
                  window.editor.viewport.setCamera({ azimuth: frames * 2, elevation: 20 });
                  frames++;
                  requestAnimationFrame(step);
                };
                requestAnimationFrame(step);
                await new Promise((resolve) => setTimeout(resolve, 5000));
                done = true;
                return frames / ((performance.now() - begin) / 1000);
                """)
            return "\(layers.first?.total ?? 0) splats, loaded in \(loaded), \(fps ?? "?") fps"
        }
        print("[RealEditorCheck] \(ply.lastPathComponent): \(result)")
    }

    /// A project folder with `scene.ply`: 2000 splats of SH degree 3 with seeded random values.
    private func makeProject() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PLYColumns.random(count: 2000, seed: 7).write(to: folder.appending(path: "scene.ply"))
        return folder
    }

    private func withSession<T>(project: URL, _ body: (EditorSession) async throws -> T) async throws -> T {
        let session = EditorSession(superSplat: dist, project: project)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        window.center()
        window.orderFrontRegardless()
        defer { window.close() }
        return try await body(session)
    }
}

/// The float columns of a binary little-endian PLY with float properties, as Brush writes them.
struct PLYColumns {
    var names: [String]
    var columns: [String: [Float]]
    var count: Int { columns[names[0]]?.count ?? 0 }

    func positionBits(_ row: Int) -> SIMD3<UInt32> {
        SIMD3(columns["x"]![row].bitPattern, columns["y"]![row].bitPattern, columns["z"]![row].bitPattern)
    }

    init(names: [String], columns: [String: [Float]]) {
        self.names = names
        self.columns = columns
    }

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        let end = try #require(data.firstRange(of: Data("end_header\n".utf8))?.upperBound)
        let header = try #require(String(data: data[..<end], encoding: .ascii))
        var count = 0
        var names: [String] = []
        for line in header.split(separator: "\n") {
            let words = line.split(separator: " ")
            if words.first == "element", words.count == 3, words[1] == "vertex" { count = Int(words[2]) ?? 0 }
            if words.first == "property" {
                try #require(words.count == 3 && words[1] == "float", "\(line) is not a float property")
                names.append(String(words[2]))
            }
        }
        try #require(data.count - end == count * names.count * 4, "unexpected size")
        // Copied: the body starts right after the header, at any alignment.
        var floats = [Float](repeating: 0, count: count * names.count)
        floats.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, from: end..<data.count) }
        self.names = names
        columns = Dictionary(uniqueKeysWithValues: names.enumerated().map { index, name in
            (name, stride(from: index, to: floats.count, by: names.count).map { floats[$0] })
        })
    }

    static func random(count: Int, seed: UInt64) -> PLYColumns {
        var generator = SeededGenerator(state: seed)
        let names = ["x", "y", "z", "scale_0", "scale_1", "scale_2", "opacity", "rot_0", "rot_1", "rot_2", "rot_3",
                     "f_dc_0", "f_dc_1", "f_dc_2"] + (0..<45).map { "f_rest_\($0)" }
        var columns = [String: [Float]]()
        for name in names {
            let range: ClosedRange<Float> = switch name {
            case "x", "y", "z": -5...5
            case let n where n.hasPrefix("scale"): -6 ... -1
            case "opacity": -6...6
            default: -1...1
            }
            columns[name] = (0..<count).map { _ in Float.random(in: range, using: &generator) }
        }
        // Unit quaternions, as Brush writes them.
        for i in 0..<count {
            let q = SIMD4(columns["rot_0"]![i], columns["rot_1"]![i], columns["rot_2"]![i], columns["rot_3"]![i])
            let unit = q / (q * q).sum().squareRoot()
            for (k, name) in ["rot_0", "rot_1", "rot_2", "rot_3"].enumerated() { columns[name]![i] = unit[k] }
        }
        return PLYColumns(names: names, columns: columns)
    }

    func write(to url: URL) throws {
        var header = "ply\nformat binary_little_endian 1.0\nelement vertex \(count)\n"
        for name in names { header += "property float \(name)\n" }
        header += "end_header\n"
        var floats = [Float]()
        floats.reserveCapacity(count * names.count)
        for i in 0..<count { for name in names { floats.append(columns[name]![i]) } }
        try (Data(header.utf8) + floats.withUnsafeBytes { Data($0) }).write(to: url)
    }
}

/// SplitMix64.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
