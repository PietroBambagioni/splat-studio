"""Compares the camera poses of a COLMAP model with a reference model of the same images.

Fits a similarity (Umeyama) robustly on the camera centers, then counts the reference images
whose aligned camera lies within 5 degrees and 5% of the mean distance of the reference cameras
from their centroid. An image missing from the model counts as wrong. Exits with status 1 when
fewer than 95% are within tolerance (M2 Verify). The tolerance separates gross errors (flipped or
misplaced cameras, 50-180 degrees off) from the disagreement of two sound reconstructions (under
2 degrees on IMG_2006), since the references are themselves SfM estimates.

    uv run python scripts/pose_check.py <reference>/images.bin <model>/images.bin
"""

import argparse
import struct
import sys
from pathlib import Path

import numpy as np
from numpy.typing import NDArray

Pose = tuple[NDArray[np.float64], NDArray[np.float64]]  # world-to-camera rotation, camera center


def read_images(path: Path) -> dict[str, Pose]:
    """Poses from a COLMAP images.bin, keyed by file name without folders."""
    data = path.read_bytes()
    (count,), offset = struct.unpack_from("<Q", data, 0), 8
    poses: dict[str, Pose] = {}
    for _ in range(count):
        _, w, x, y, z, tx, ty, tz, _ = struct.unpack_from("<I7dI", data, offset)
        offset += 64
        end = data.index(b"\0", offset)
        name = data[offset:end].decode().split("/")[-1]
        offset = end + 1
        (points,) = struct.unpack_from("<Q", data, offset)
        offset += 8 + points * 24
        rotation = np.array([
            [1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
            [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
            [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)],
        ])
        poses[name] = (rotation, -rotation.T @ np.array([tx, ty, tz]))
    return poses


def similarity(
    x: NDArray[np.float64], y: NDArray[np.float64]
) -> tuple[float, NDArray[np.float64], NDArray[np.float64], NDArray[np.float64]]:
    """Scale, rotation and means such that y ≈ scale * R (x - mean_x) + mean_y (Umeyama)."""
    mx, my = x.mean(0), y.mean(0)
    u, s, vt = np.linalg.svd((y - my).T @ (x - mx))
    d = np.diag([1.0, 1.0, np.sign(np.linalg.det(u @ vt))])
    return float((s * np.diag(d)).sum() / ((x - mx) ** 2).sum()), u @ d @ vt, mx, my


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("reference", type=Path)
    parser.add_argument("model", type=Path)
    args = parser.parse_args()
    reference, model = read_images(args.reference), read_images(args.model)
    names = sorted(set(reference) & set(model))
    if len(names) < 3:
        print(f"only {len(names)} images in common")
        return 1
    cm = np.array([model[n][1] for n in names])
    cr = np.array([reference[n][1] for n in names])
    radius = float(np.linalg.norm(cr - cr.mean(0), axis=1).mean())

    # Fit on random triples, keep the fit that brings most centers within 5% of the radius.
    rng = np.random.default_rng(0)
    best: NDArray[np.bool_] | None = None
    for _ in range(2000):
        pick = rng.choice(len(names), 3, replace=False)
        with np.errstate(divide="ignore", invalid="ignore"):  # coincident centers: NaN, no inliers
            scale, r, mm, mr = similarity(cm[pick], cr[pick])
            inliers = np.linalg.norm(scale * (cm - mm) @ r.T + mr - cr, axis=1) < 0.05 * radius
        if best is None or inliers.sum() > best.sum():
            best = inliers
    assert best is not None
    if best.sum() < 3:  # a degenerate model: no similarity fits
        print(f"{len(reference)} reference images, {len(names)} in the model; no similarity fits 3 cameras")
        print(f"within 5 deg and 5% of the radius: 0 of {len(reference)} (0.0%)")
        return 1
    scale, r, mm, mr = similarity(cm[best], cr[best])

    distance = np.linalg.norm(scale * (cm - mm) @ r.T + mr - cr, axis=1) / radius
    angle = np.array([
        # Reference world-to-camera against the model's, expressed in the reference frame.
        np.degrees(np.arccos(np.clip((np.trace(reference[n][0] @ (model[n][0] @ r.T).T) - 1) / 2, -1, 1)))
        for n in names
    ])
    good = int(((angle <= 5.0) & (distance <= 0.05)).sum())
    share = good / len(reference)
    print(f"{len(reference)} reference images, {len(names)} in the model; "
          f"median rotation {np.median(angle):.2f} deg, median center {np.median(distance):.4f} of the radius")
    print(f"within 5 deg and 5% of the radius: {good} of {len(reference)} ({share:.1%})")
    return 0 if share >= 0.95 else 1


if __name__ == "__main__":
    sys.exit(main())
