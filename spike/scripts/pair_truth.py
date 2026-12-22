"""Judges the verified pairs of COLMAP databases by the camera poses of a reference model.

Two verifiers never accept the same pairs, as RANSAC is random, and a count does not say which one is
right. Here a pair is right if at least half of its inliers lie within 6 px of the epipolar lines that
the reference poses give, after removing the model's radial distortion. All databases must hold the same
images and keypoints; the first is the one the others' extra pairs are counted against. The model needs
one SIMPLE_RADIAL or PINHOLE camera.

    uv run python scripts/pair_truth.py <model folder> <database.db> [<database.db> ...]
"""

import argparse
import sqlite3
import struct
import sys
from pathlib import Path

import numpy as np
from numpy.typing import NDArray

from pose_check import Pose, read_images

MAX_IMAGES = 2_147_483_647  # COLMAP's kMaxNumImages: pair_id = id1 * MAX_IMAGES + id2, id1 < id2.
MAX_ERROR = 6.0
Inliers = dict[int, NDArray[np.uint32]]


def read_camera(path: Path) -> tuple[float, NDArray[np.float64], float]:
    """Focal length, principal point and radial distortion of the first camera of a cameras.bin."""
    data = path.read_bytes()
    (model,) = struct.unpack_from("<i", data, 12)
    if model == 1:  # PINHOLE: fx, fy, cx, cy
        fx, _, cx, cy = struct.unpack_from("<4d", data, 32)
        return fx, np.array([cx, cy]), 0.0
    if model == 2:  # SIMPLE_RADIAL: f, cx, cy, k
        f, cx, cy, k = struct.unpack_from("<4d", data, 32)
        return f, np.array([cx, cy]), k
    raise ValueError(f"camera model {model} is not supported")


def undistorted(points: NDArray[np.float64], k: float) -> NDArray[np.float64]:
    """Homogeneous rays of normalized image points, by fixed-point iteration."""
    rays = points.copy()
    for _ in range(10):
        rays = points / (1 + k * (rays**2).sum(1, keepdims=True))
    return np.c_[rays, np.ones(len(rays))]


def fitting_share(x: NDArray[np.float64], y: NDArray[np.float64], a: Pose, b: Pose, focal: float) -> float:
    """The share of matched rays within MAX_ERROR px (Sampson) of the geometry of two poses."""
    rotation = b[0] @ a[0].T
    t = b[0] @ (a[1] - b[1])
    essential = np.array([[0, -t[2], t[1]], [t[2], 0, -t[0]], [-t[1], t[0], 0]]) @ rotation
    line2, line1 = x @ essential.T, y @ essential
    norm = np.sqrt((line2[:, :2] ** 2).sum(1) + (line1[:, :2] ** 2).sum(1))
    return float((np.abs((y * line2).sum(1)) / norm * focal < MAX_ERROR).mean())


def read_inliers(path: Path) -> Inliers:
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    rows = db.execute("SELECT pair_id, data FROM two_view_geometries WHERE rows >= 15")
    return {pair: np.frombuffer(data, np.uint32).reshape(-1, 2) for pair, data in rows}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("model", type=Path)
    parser.add_argument("databases", type=Path, nargs="+")
    args = parser.parse_args()

    poses = read_images(args.model / "images.bin")
    focal, center, k = read_camera(args.model / "cameras.bin")
    db = sqlite3.connect(f"file:{args.databases[0]}?mode=ro", uri=True)
    names = {image: name.split("/")[-1] for image, name in db.execute("SELECT image_id, name FROM images")}
    rays = {
        image: undistorted((np.frombuffer(data, np.float32).reshape(rows, cols)[:, :2] - center) / focal, k)
        for image, rows, cols, data in db.execute("SELECT image_id, rows, cols, data FROM keypoints WHERE rows > 0")
    }
    first: Inliers | None = None
    for path in args.databases:
        pairs = read_inliers(path)
        first = pairs if first is None else first
        share: dict[int, float] = {}
        for pair, inliers in pairs.items():
            b = pair % MAX_IMAGES
            a = (pair - b) // MAX_IMAGES
            if names[a] in poses and names[b] in poses:
                share[pair] = fitting_share(
                    rays[a][inliers[:, 0]], rays[b][inliers[:, 1]], poses[names[a]], poses[names[b]], focal)
        right = {pair for pair, value in share.items() if value >= 0.5}
        extra = share.keys() - first.keys()
        total = sum(len(pairs[pair]) for pair in share)
        fitting = sum(len(pairs[pair]) * value for pair, value in share.items())
        print(f"{path}: {len(share)} pairs judged, {len(right)} right, {len(share) - len(right)} wrong; "
              f"{fitting / total:.2%} of {total} inliers fit; not in the first: {len(extra)}, {len(extra & right)} right")
    return 0


if __name__ == "__main__":
    sys.exit(main())
