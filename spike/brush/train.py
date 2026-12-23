"""Train a COLMAP dataset with the changed Brush and score it on held-out photos.

A recipe is a number of steps and of splats; everything else follows from the steps. `upstream` runs any Brush with the
arguments the app gives it, for comparison. The scores are those of Brush at the end of the training, plus the PSNR with the
best factor per channel for each photo: a phone changes its exposure while it films, and a trainer that corrects for it is
not comparable with one that does not by the plain PSNR. The seconds go from the launch to the end, without the scoring.

Run from spike/:
    uv run brush/train.py DATASET OUTPUT [--recipe short|standard|long] [--test-every 8] [--seed 42]
    uv run brush/train.py DATASET OUTPUT --recipe upstream --brush tools/brush-main-d43bd1e/brush-cli
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
from PIL import Image

TOOLS = Path(__file__).resolve().parent.parent / "tools"
# Steps and most splats.
RECIPES = {"short": (8_000, 1_500_000), "standard": (13_000, 2_000_000), "long": (26_000, 3_000_000)}


def recipe_arguments(steps: int, splats: int) -> list[str]:
    """The settings of DECISIONS.md, 2026-12-23, for any number of steps."""
    growth = steps * 8 // 13
    settings = {
        "total-train-iters": steps,
        "refine-every": round(steps / 39),
        "growth-stop-iter": growth,
        "coarse-until-iter": growth,
        "sample-until-iter": steps,
        "average-from-iter": steps * 11 // 13,
        "max-splats": splats,
        "ssim-weight": 0.5,
        "lr-factors": f"0:3,{steps}:1.5",
        "lr-coeffs-sh-scale": 3.3,
        "lr-mean": 6e-5,
        "lr-mean-end": 6e-7,
    }
    return [str(x) for name, value in settings.items() for x in (f"--{name}", value)]


def best_factor_psnr(photo_path: Path, render_path: Path) -> float:
    """PSNR of a render after the factor on each channel that brings it closest to its photo."""

    def load(path: Path) -> np.ndarray:
        with Image.open(path) as image:
            return np.asarray(image.convert("RGB"), dtype=np.float64) / 255

    photo, render = load(photo_path), load(render_path)
    factors = np.ones(3)
    for _ in range(3):  # Clipping makes it slightly nonlinear.
        open_ = (photo < 0.98) & (render * factors < 1)
        factors = (render * photo * open_).sum((0, 1)) / np.maximum((render**2 * open_).sum((0, 1)), 1e-9)
    return float(-10 * np.log10(np.mean((np.minimum(render * factors, 1) - photo) ** 2)))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dataset", type=Path, help="directory with images/ and sparse/0")
    parser.add_argument("output", type=Path, help="run directory (must not exist)")
    parser.add_argument("--recipe", choices=[*RECIPES, "upstream"], default="standard")
    parser.add_argument("--test-every", type=int, default=8, help="hold out every Nth photo")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--no-exposures", action="store_true", help="for photos taken with the same exposure")
    parser.add_argument("--no-fill", action="store_true", help="for objects outdoors: around them the gaps between the points are not walls")
    parser.add_argument("--export-every", type=int, help="as the app does, for its preview; only at the end if not given")
    parser.add_argument("--brush", type=Path, default=TOOLS / "brush-d43bd1e-fast/brush-cli")
    args, more = parser.parse_known_args()
    if not (args.dataset / "sparse/0").is_dir() or not (args.dataset / "images").is_dir():
        parser.error(f"{args.dataset} needs images/ and sparse/0")
    args.output.mkdir(parents=True)

    steps = RECIPES[args.recipe][0] if args.recipe in RECIPES else 30_000
    if args.recipe in RECIPES:
        recipe = recipe_arguments(*RECIPES[args.recipe])
        recipe += ["--match-exposures"] * (not args.no_exposures) + ["--fill-gaps"] * (not args.no_fill)
    else:
        recipe = ["--total-train-iters", str(steps)]
    command = [str(args.brush), str(args.dataset), *recipe, "--sh-degree", "3", "--seed", str(args.seed), "--export-every",
               str(args.export_every or steps), "--export-path", str(args.output.resolve()), "--eval-split-every", str(args.test_every),
               "--eval-every", str(steps), "--eval-save-to-disk", *more]
    environment = dict(os.environ, RUST_LOG="info")
    scores, splats = None, 0
    launched = evaluation_began = evaluation_ended = time.monotonic()
    with (args.output / "train.log").open("w") as log, subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=environment
    ) as run:
        assert run.stdout
        for line in run.stdout:
            log.write(line)
            if "Running evaluation" in line:
                evaluation_began = time.monotonic()
            if found := re.search(r"Refine iter \d+, (\d+) splats", line):
                splats = int(found[1])
            if found := re.search(r"Eval iter \d+: PSNR ([\d.]+), ssim ([\d.]+)", line):
                scores = (float(found[1]), float(found[2]))
                evaluation_ended = time.monotonic()
    seconds = time.monotonic() - launched - (evaluation_ended - evaluation_began)
    if run.returncode != 0 or not scores:
        print(f"Brush ended with {run.returncode}, see {args.output / 'train.log'}", file=sys.stderr)
        return 1

    renders = sorted((args.output / f"eval_{steps}/images").rglob("*.png"))
    photos = {path.relative_to(args.dataset / "images").with_suffix(""): path for path in (args.dataset / "images").rglob("*.*")}
    pairs = [(photos[path.relative_to(args.output / f"eval_{steps}/images").with_suffix("")], path) for path in renders]
    with ThreadPoolExecutor(4) as pool:
        corrected = list(pool.map(lambda pair: best_factor_psnr(*pair), pairs))
    report = {
        "recipe": args.recipe,
        "seconds": round(seconds, 1),
        "psnr": round(scores[0], 2),
        "psnr with the best factor": round(float(np.mean(corrected)), 2),
        "ssim": round(scores[1], 4),
        "splats": splats,
        "held-out photos": len(renders),
        "command": command[2:],
    }
    (args.output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({name: value for name, value in report.items() if name != "command"}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
