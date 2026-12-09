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
