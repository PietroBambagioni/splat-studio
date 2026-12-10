import Foundation
import Testing
@testable import StudioCore

/// Runs the frames and blur steps on a real capture, for manual inspection and timing.
/// Enabled only when both variables are set:
///
///     STUDIOCORE_MEDIA=/path/to/video.mov STUDIOCORE_MEDIA_OUT=/path/to/new/folder \
///         swift test --filter RealMediaChecks
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_MEDIA_OUT"] != nil))
struct RealMediaChecks {
    @Test func framesAndBlurOnRealCapture() async throws {
        let environment = ProcessInfo.processInfo.environment
        let media = URL(filePath: try #require(environment["STUDIOCORE_MEDIA"]))
        let root = URL(filePath: try #require(environment["STUDIOCORE_MEDIA_OUT"]))

        let store = try ProjectStore.create(at: root, name: media.deletingPathExtension().lastPathComponent)
        try await store.importSource(at: media)
        let clock = ContinuousClock()
        let start = clock.now
        try await store.run([FramesStep()])
        let framesTime = clock.now - start
        try await store.run([FramesStep(), BlurStep()])
        let blurTime = clock.now - start - framesTime

        let report = try JSONDecoder().decode(
            BlurReport.self, from: Data(contentsOf: root.appending(path: "blur/\(BlurReport.fileName)")))
        let scores = report.entries.map(\.score).sorted()
        print("""
            frames: \(report.entries.count) candidates in \(framesTime)
            blur: \(report.entries.filter(\.selected).count) selected in \(blurTime)
            scores: min \(scores.first ?? 0), median \(scores[scores.count / 2]), max \(scores.last ?? 0)
            """)
    }
}

/// Compares `ColmapModel` with COLMAP's own `model_analyzer` on a real model. Enabled only when
/// the variable is set and COLMAP is installed:
///
///     STUDIOCORE_COLMAP_MODEL=/path/to/sparse/0 swift test --filter RealColmapModelCheck
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIOCORE_COLMAP_MODEL"] != nil))
struct RealColmapModelCheck {
    @Test func matchesModelAnalyzer() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["STUDIOCORE_COLMAP_MODEL"])
        let model = try ColmapModel.read(from: URL(filePath: path))

        let analyzer = Process()
        analyzer.executableURL = URL(filePath: "/opt/homebrew/bin/colmap")
        analyzer.arguments = ["model_analyzer", "--path", path]
        let pipe = Pipe()
        analyzer.standardOutput = pipe
        analyzer.standardError = pipe
        try analyzer.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        analyzer.waitUntilExit()
        func value(_ label: String) throws -> Double {
            let line = try #require(output.split(separator: "\n").first { $0.contains("] \(label): ") })
            return try #require(Double(line.split(separator: ": ").last!.replacing("px", with: "")))
        }

        #expect(Double(model.cameras.count) == (try value("Cameras")))
        #expect(Double(model.images.count) == (try value("Registered images")))
        #expect(Double(model.points.count) == (try value("Points")))
        #expect(Double(model.images.map(\.observationCount).reduce(0, +)) == (try value("Observations")))
        #expect(Double(model.points.map(\.trackLength).reduce(0, +)) == (try value("Observations")))
        #expect(abs(model.meanReprojectionError - (try value("Mean reprojection error"))) < 1e-5)
    }
}
