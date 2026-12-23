import Foundation
import Synchronization

/// brush-cli (Brush `main` d43bd1e with the changes in `spike/brush`): its arguments, and what it prints. It
/// draws its progress only on a terminal, so it runs under a pseudo-terminal (see `DECISIONS.md`).
public enum Brush {
    /// Mean scores over the held-out images.
    public struct Evaluation: Codable, Equatable, Sendable {
        public var iteration: Int
        public var psnr: Double
        public var ssim: Double
    }

    public static let logName = "train.log"

    /// The recipe for long videos in minutes: `recipe_arguments` in `spike/brush/train.py`, where the
    /// rest follows from the steps (see `DECISIONS.md`, 2026-12-23).
    private static func recipe(steps: Int, quality: TrainingQuality) -> [String] {
        let growth = steps * 8 / 13
        return [
            "--refine-every", String(Int((Double(steps) / 39).rounded())), "--growth-stop-iter", String(growth),
            "--coarse-until-iter", String(growth), "--sample-until-iter", String(steps),
            "--average-from-iter", String(steps * 11 / 13), "--max-splats", quality == .fast ? "2000000" : "3000000",
            "--ssim-weight", "0.5", "--lr-factors", "0:3,\(steps):1.5", "--lr-coeffs-sh-scale", "3.3",
            "--lr-mean", "6e-5", "--lr-mean-end", "6e-7", "--match-exposures", "--fill-gaps",
        ]
    }

    static func arguments(dataset: URL, output: URL, parameters: TrainingParameters) -> [String] {
        var arguments = [
            dataset.path(percentEncoded: false),
            "--total-train-iters", String(parameters.iterations), "--sh-degree", String(parameters.shDegree),
            "--seed", String(parameters.seed), "--export-every", String(parameters.exportEvery),
            "--export-path", output.path(percentEncoded: false),
        ]
        if let every = parameters.evalSplitEvery {
            arguments += ["--eval-every", String(parameters.iterations), "--eval-split-every", String(every)]
        }
        if let quality = parameters.quality {
            arguments += recipe(steps: parameters.iterations, quality: quality)
        } else if let every = parameters.refineEvery {
            arguments += ["--refine-every", String(every)]
        }
        return arguments
    }

    /// Progress from one line of brush-cli's terminal output: the step counter of its progress bar
    /// ("1234/30000 Steps") or the dataset loading log line.
    static func progress(in line: String) -> (stage: String, fraction: Double?)? {
        if let match = line.firstMatch(of: /(\d+)\/(\d+) +Steps/),
           let done = Double(match.1), let total = Double(match.2), total > 0 {
            return ("Training", done / total)
        }
        if line.hasSuffix("] Loading dataset") { return ("Loading dataset", nil) }
        return nil
    }

    /// The scores in a log line or spinner message: "Eval iter 30000: PSNR 26.06, ssim 0.89".
    static func evaluation(in line: String) -> Evaluation? {
        guard let match = line.firstMatch(of: /Eval iter (\d+): PSNR ([0-9.]+), ssim ([0-9.]+)/),
              let iteration = Int(match.1), let psnr = Double(match.2), let ssim = Double(match.3)
        else { return nil }
        return Evaluation(iteration: iteration, psnr: psnr, ssim: ssim)
    }
}
