import Foundation

/// The program that trains the splats.
public enum Trainer: String, Codable, CaseIterable, Sendable {
    /// Our own, in `Trainer/`: the recipe of InstantGS on Metal.
    case instantGS = "instantgs"
    /// Brush `main` d43bd1e with the changes in `spike/brush`.
    case brush

    /// Its file in the app, next to the app's own executable.
    public var executableName: String {
        switch self {
        case .instantGS: "igs"
        case .brush: "brush-cli"
        }
    }
}

/// How long to train, when the trainer's recipe sets everything else.
public enum TrainingQuality: String, Codable, CaseIterable, Sendable {
    /// 1 to 2 minutes on 200 to 1,000 photos.
    case fast
    /// 2.5 to 4.5 minutes on 200 to 1,000 photos.
    case high
}

/// The settings of a training run, as `run.json` keeps them.
public struct TrainingParameters: Codable, Equatable, Sendable {
    public var iterations = 30_000
    public var shDegree = 3
    public var seed = 42
    /// A PLY snapshot every this many steps (the live preview); the last step is always exported.
    public var exportEvery = 1_000
    /// Every nth image is held out and scored after the last step; nil trains on all images.
    public var evalSplitEvery: Int?
    /// Steps between refinements, where Brush grows and prunes splats; nil keeps Brush's default,
    /// 200. Brush advises about the number of images it takes to cover the scene (see `DECISIONS.md`).
    public var refineEvery: Int?
    /// Nil in the runs saved before there was a choice: Brush.
    public var trainer: Trainer?
    /// Nil trains Brush for `iterations`, with its own settings: the only way before the recipes.
    public var quality: TrainingQuality?

    public init() {}

    /// With a quality, the steps, the snapshots and the SH degree are those of the trainer's recipe for a
    /// dataset of `photos` images; without one, nothing changes.
    func planned(photos: Int) -> TrainingParameters {
        var planned = self
        switch (trainer ?? .brush, quality) {
        case (.brush, nil): break
        case (.brush, let quality?): (planned.iterations, planned.exportEvery) = quality == .fast ? (13_000, 1_000) : (26_000, 2_000)
        case (.instantGS, let quality):
            planned.quality = quality ?? .high
            let longer = InstantGS.stretch(planned.quality!, photos: photos)
            (planned.iterations, planned.exportEvery) = (InstantGS.steps * longer - 1, InstantGS.steps / 10 * longer)
        }
        // The recipes are for degree 3; the settings may still have that of an earlier run by steps.
        if planned.quality != nil { planned.shDegree = 3 }
        return planned
    }

    /// The command line of the trainer. The steps must be `planned`.
    func arguments(dataset: URL, output: URL) throws -> [String] {
        guard iterations > 0, exportEvery > 0, (0...3).contains(shDegree), (evalSplitEvery ?? 2) >= 2, (refineEvery ?? 1) >= 1
        else { throw TrainingError.invalidParameters }
        return switch trainer ?? .brush {
        case .brush: Brush.arguments(dataset: dataset, output: output, parameters: self)
        case .instantGS: InstantGS.arguments(dataset: dataset, output: output, parameters: self)
        }
    }
}

/// Our own trainer, `igs`. It prints its progress and scores as Brush does.
enum InstantGS {
    /// The steps of InstantGS's Quality preset; the last one is not run.
    static let steps = 1_600

    /// How many times those steps a quality takes. More always help: a long video needs them for
    /// each photo to be seen often enough. The numbers rest on three scenes (see `DECISIONS.md`).
    static func stretch(_ quality: TrainingQuality, photos: Int) -> Int {
        switch quality {
        case .fast: photos > 400 ? 2 : 1
        case .high: photos > 500 ? 5 : 3
        }
    }

    static func arguments(dataset: URL, output: URL, parameters: TrainingParameters) -> [String] {
        [
            dataset.path(percentEncoded: false), output.path(percentEncoded: false), "--standard",
            "--longer", String((parameters.iterations + 1) / steps), "--seed", String(parameters.seed),
            "--export-every", String(parameters.exportEvery), "--test-every", String(parameters.evalSplitEvery ?? 0),
        ]
    }
}
