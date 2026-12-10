import Foundation
import Synchronization
import Testing
@testable import StudioCore

@Suite struct BlurStepTests {
    /// A frames directory with two video groups and a photo:
    /// group 0 = [flat, sharp], group 1 = [sharp, flat], then a flat photo.
    private func makeFrames(in sandbox: borrowing Sandbox) throws -> URL {
        let frames = sandbox.folder.appending(path: "frames")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: false)
        let layout: [(String, Pattern, Int?)] = [
            ("v_00001.jpg", .flat, 0), ("v_00002.jpg", .checkerboard, 0),
            ("v_00003.jpg", .checkerboard, 1), ("v_00004.jpg", .flat, 1),
            ("photo.jpg", .flat, nil),
        ]
        for (name, pattern, _) in layout {
            try writePhoto(to: frames.appending(path: name), width: 256, height: 144, pattern: pattern)
        }
        let index = FrameIndex(frames: layout.map { name, _, group in
            .init(name: name, source: group == nil ? "photo.jpg" : "v.mov", time: group.map(Double.init), group: group)
        })
        try JSONEncoder().encode(index).write(to: frames.appending(path: FrameIndex.fileName))
        return frames
    }

    private func runStep(
        _ parameters: BlurStep.Parameters = .init(), in sandbox: borrowing Sandbox
    ) async throws -> (BlurReport, [String]) {
        let input = try makeFrames(in: sandbox)
        let output = sandbox.folder.appending(path: "blur")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try await BlurStep(parameters: parameters).run(input: input, output: output, progress: .ignored)
        let report = try JSONDecoder().decode(
            BlurReport.self, from: Data(contentsOf: output.appending(path: BlurReport.fileName)))
        let images = try FileManager.default.contentsOfDirectory(
            atPath: output.appending(path: BlurStep.imagesDirectory).path(percentEncoded: false)).sorted()
        return (report, images)
    }

    @Test func laplacianVarianceSeparatesSharpFromFlat() throws {
        let sandbox = try Sandbox()
        let sharp = sandbox.folder.appending(path: "sharp.jpg")
        let flat = sandbox.folder.appending(path: "flat.jpg")
        try writePhoto(to: sharp, width: 256, height: 144, pattern: .checkerboard)
        try writePhoto(to: flat, width: 256, height: 144, pattern: .flat)
        let sharpScore = try Imaging.laplacianVariance(of: sharp, width: 1024)
        let flatScore = try Imaging.laplacianVariance(of: flat, width: 1024)
        #expect(sharpScore > 100 * max(flatScore, 1))
    }

    @Test func keepsSharpestOfEachGroupAndAllPhotos() async throws {
        let sandbox = try Sandbox()
        let (report, images) = try await runStep(in: sandbox)
        #expect(report.entries.map(\.reason) == [.sharperInGroup, .sharpest, .sharpest, .sharperInGroup, .photo])
        #expect(images == ["photo.jpg", "v_00002.jpg", "v_00003.jpg"])
    }

    @Test func overridesWin() async throws {
        let sandbox = try Sandbox()
        let (report, images) = try await runStep(
            .init(overrides: ["v_00001.jpg": .keep, "photo.jpg": .drop]), in: sandbox)
        #expect(report.entries.map(\.reason) == [.keptByUser, .sharpest, .sharpest, .sharperInGroup, .droppedByUser])
        #expect(images == ["v_00001.jpg", "v_00002.jpg", "v_00003.jpg"])
    }

    @Test func selectIsPureAndMatchesTheRule() {
        let frames: [FrameIndex.Frame] = [
            .init(name: "a", source: "v", time: 0, group: 0), .init(name: "b", source: "v", time: 1, group: 0),
            .init(name: "c", source: "v", time: 2, group: 1), .init(name: "d", source: "v", time: 3, group: 1),
            .init(name: "p", source: "p", time: nil, group: nil),
        ]
        // Group 1 ties: the first frame wins.
        let entries = BlurStep.select(frames: frames, scores: [1, 5, 3, 3, 0], overrides: ["a": .keep, "p": .drop])
        #expect(entries.map(\.reason) == [.keptByUser, .sharpest, .sharpest, .sharperInGroup, .droppedByUser])
        #expect(entries.map(\.selected) == [true, true, true, false, false])
        #expect(entries.map(\.score) == [1, 5, 3, 3, 0])
    }

    @Test func unknownOverrideFails() async throws {
        let sandbox = try Sandbox()
        await #expect(throws: BlurError.unknownFrames(["gone.jpg"])) {
            try await runStep(.init(overrides: ["gone.jpg": .keep]), in: sandbox)
        }
    }
}

@Suite struct FramesAndBlurPipelineTests {
    /// Candidates alternate flat and sharp, so the blur step must keep the second of each pair.
    @Test func pipelineKeepsSharpCandidates() async throws {
        let sandbox = try Sandbox()
        // 30 fps, 2 s; 10 candidates, one every 6 frames. Segment k (frames 6k..<6k+6) is sharp
        // when k is odd, so each pair of candidates is (flat, sharp).
        let video = sandbox.folder.appending(path: "walk.mov")
        try await writeVideo(to: video, width: 320, height: 180, fps: 30, frameCount: 60) {
            ($0 / 6) % 2 == 1 ? .checkerboard : .flat
        }
        let store = try ProjectStore.create(at: sandbox.projectRoot, name: "Walk")
        try await store.importSource(at: video)

        let steps: [any PipelineStep] = [
            FramesStep(parameters: .init(targetFrames: 5, candidatesPerFrame: 2)), BlurStep(),
        ]
        let reports = Mutex<[StepProgress]>([])
        #expect(try await store.run(steps) { progress in reports.withLock { $0.append(progress) } } == [.frames, .blur])
        let selected = try FileManager.default.contentsOfDirectory(
            atPath: sandbox.projectRoot.appending(path: "blur/images").path(percentEncoded: false)).sorted()
        #expect(selected == ["walk_00002.jpg", "walk_00004.jpg", "walk_00006.jpg", "walk_00008.jpg", "walk_00010.jpg"])

        // The frame index of the selection, which SfM reads to know each frame's source.
        let index = try JSONDecoder().decode(
            FrameIndex.self, from: Data(contentsOf: sandbox.projectRoot.appending(path: "blur/\(FrameIndex.fileName)")))
        #expect(index.frames.map(\.name) == selected)
        #expect(index.frames.allSatisfy { $0.source == "walk.mov" })

        let progress = reports.withLock { $0 }
        for step in [StepID.frames, .blur] {
            let fractions = progress.filter { $0.step == step }.compactMap(\.fraction)
            #expect(!fractions.isEmpty, "\(step)")
            #expect(fractions.last == 1, "\(step)")
        }
        #expect(progress.first?.step == .frames && progress.last?.step == .blur)
    }
}
