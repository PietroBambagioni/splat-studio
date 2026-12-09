# /// script
# requires-python = ">=3.12"
# dependencies = ["opencv-python-headless>=4.10", "numpy>=2.0"]
# ///
"""Keep the sharpest frame in each window of consecutive video frames.

Sharpness is the variance of the Laplacian on the grayscale image.
"""

import argparse
import shutil
import sys
from pathlib import Path

import cv2
import numpy as np


def sharpness(path: Path) -> float:
    image = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
    if image is None:
        raise ValueError(f"cannot read image: {path}")
    return float(cv2.Laplacian(image, cv2.CV_64F).var())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidates", type=Path, help="directory of sequentially named frames")
    parser.add_argument("output", type=Path, help="directory for the selected frames (must not exist)")
    parser.add_argument("--window", type=int, default=2, help="consecutive frames per window")
    args = parser.parse_args()

    if args.window < 1:
        parser.error("--window must be >= 1")
    frames = sorted(args.candidates.glob("*.jpg"))
    if not frames:
        parser.error(f"no .jpg frames in {args.candidates}")
    args.output.mkdir(parents=True, exist_ok=False)

    scores = np.array([sharpness(f) for f in frames])
    selected = [
        frames[start + int(np.argmax(scores[start : start + args.window]))]
        for start in range(0, len(frames), args.window)
    ]
    for frame in selected:
        shutil.copy2(frame, args.output / frame.name)

    kept = np.array([scores[frames.index(f)] for f in selected])
    print(f"candidates: {len(frames)}  selected: {len(selected)}")
    print(f"sharpness all:      p5={np.percentile(scores, 5):.1f}  median={np.median(scores):.1f}")
    print(f"sharpness selected: p5={np.percentile(kept, 5):.1f}  median={np.median(kept):.1f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
