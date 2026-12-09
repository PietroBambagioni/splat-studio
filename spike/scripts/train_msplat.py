"""Train msplat on an undistorted COLMAP dataset and evaluate on held-out views.

The test views are every Nth image in filename order, as in msplat, Brush and the 3DGS
reference code. With --renders, the test views are also saved as 8-bit PNGs named after
their source image, so scripts/eval_renders.py can score every trainer the same way.

Run from the spike/ uv project:
    uv run scripts/train_msplat.py <dataset_dir> <output_dir> [--renders]
"""

import argparse
import json
import sys
import time
from pathlib import Path

import msplat
import numpy as np
from PIL import Image

IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png"}


def test_image_names(images_dir: Path, test_every: int) -> list[str]:
    names = sorted(p.name for p in images_dir.iterdir() if p.suffix.lower() in IMAGE_SUFFIXES)
    return names[::test_every]


def save_renders(trainer: msplat.GaussianTrainer, names: list[str], images_dir: Path, out_dir: Path) -> None:
    out_dir.mkdir()
    for index, name in enumerate(names):
        rendered = np.asarray(trainer.render(index, use_test=True))
        with Image.open(images_dir / name) as reference:
            expected = (reference.height, reference.width, 3)
        if rendered.shape != expected:
            raise RuntimeError(f"render of {name} is {rendered.shape}, expected {expected}")
        # Same quantization as Brush's eval export: clamp to [0, 1], scale, round.
        pixels = np.round(np.clip(rendered, 0.0, 1.0) * 255.0).astype(np.uint8)
        Image.fromarray(pixels).save(out_dir / f"{Path(name).stem}.png")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dataset", type=Path, help="directory with images/ and sparse/0")
    parser.add_argument("output", type=Path, help="run directory (must not exist)")
    parser.add_argument("--iterations", type=int, default=30_000)
    parser.add_argument("--test-every", type=int, default=8, help="hold out every Nth image")
    parser.add_argument("--renders", action="store_true", help="save test-view renders to <output>/renders")
    args = parser.parse_args()

    images_dir = args.dataset / "images"
    if not (args.dataset / "sparse" / "0").is_dir() or not images_dir.is_dir():
        parser.error(f"{args.dataset} needs images/ and sparse/0")
    args.output.mkdir(parents=True, exist_ok=False)
    ply_path = args.output / "final.ply"

    dataset = msplat.load_dataset(str(args.dataset), eval_mode=True, test_every=args.test_every)
    print(f"train cameras: {dataset.num_train}  test cameras: {dataset.num_test}", flush=True)
    names = test_image_names(images_dir, args.test_every)
    if len(names) != dataset.num_test:
        raise RuntimeError(f"{len(names)} test images on disk, msplat holds out {dataset.num_test}")

    config = msplat.TrainingConfig(iterations=args.iterations, output=str(ply_path))
    trainer = msplat.GaussianTrainer(dataset, config)

    def on_step(stats: msplat.TrainingStats) -> None:
        print(
            f"step={stats.iteration:>6}  splats={stats.splat_count:>9,}  ms={stats.ms_per_step:.1f}",
            flush=True,
        )

    start = time.perf_counter()
    trainer.train(on_step, callback_every=1000)
    msplat.sync()
    train_seconds = time.perf_counter() - start

    trainer.export_ply(str(ply_path))
    if args.renders:
        save_renders(trainer, names, images_dir, args.output / "renders")
    metrics = {**trainer.evaluate(), "train_seconds": round(train_seconds, 1)}
    (args.output / "metrics.json").write_text(json.dumps(metrics, indent=2))
    print(json.dumps(metrics), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
