# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow", "scikit-image"]
# ///
"""Score test-view renders against the dataset images with one metric implementation.

Test views are every Nth image in filename order. Each render must be a PNG named after its
source image (`000001.jpg` -> `000001.png`) with the same size. PSNR is computed per image on
[0, 1] RGB and averaged over images, as in the 3DGS reference evaluation; SSIM uses an 11x11
Gaussian window with sigma 1.5, the same as the 3DGS reference.

Run: uv run scripts/eval_renders.py <images_dir> <renders_dir> [--test-every 8]
"""

import argparse
import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from skimage.metrics import structural_similarity

IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png"}


def load_rgb(path: Path) -> np.ndarray:
    with Image.open(path) as image:
        return np.asarray(image.convert("RGB"), dtype=np.float64) / 255.0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("images", type=Path, help="dataset images directory")
    parser.add_argument("renders", type=Path, help="directory with one PNG per test view")
    parser.add_argument("--test-every", type=int, default=8)
    args = parser.parse_args()

    names = sorted(p.name for p in args.images.iterdir() if p.suffix.lower() in IMAGE_SUFFIXES)
    test_names = names[:: args.test_every]
    missing = [n for n in test_names if not (args.renders / f"{Path(n).stem}.png").is_file()]
    if missing:
        parser.error(f"{len(missing)} test views have no render, e.g. {missing[:3]}")

    psnrs, ssims = [], []
    for name in test_names:
        reference = load_rgb(args.images / name)
        rendered = load_rgb(args.renders / f"{Path(name).stem}.png")
        if rendered.shape != reference.shape:
            parser.error(f"{name}: render {rendered.shape} vs image {reference.shape}")
        mse = float(np.mean((rendered - reference) ** 2))
        psnrs.append(-10.0 * np.log10(mse))
        ssims.append(
            structural_similarity(
                rendered,
                reference,
                data_range=1.0,
                channel_axis=2,
                gaussian_weights=True,
                sigma=1.5,
                use_sample_covariance=False,
            )
        )

    result = {
        "num_test": len(test_names),
        "psnr": round(float(np.mean(psnrs)), 3),
        "ssim": round(float(np.mean(ssims)), 4),
        "psnr_min": round(float(np.min(psnrs)), 3),
        "psnr_max": round(float(np.max(psnrs)), 3),
    }
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
