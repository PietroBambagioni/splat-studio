"""Compares the SIFT features of two COLMAP databases extracted from the same images.

Every reference keypoint is paired with the keypoint of the other database that agrees best in
orientation and scale among those within 0.5 px (one position can carry two orientations). Reports
the share of reference keypoints with a keypoint within 0.5 px (the S5 criterion of METAL_PORT.md),
the share that also agrees within 10 degrees and 10% of scale, and the position and descriptor
distances of those. Descriptors are COLMAP's uint8 vectors of norm 512. Images are keyed by name:
extraction is multi-threaded, so ids differ between runs. Exits with status 1 when fewer than 99% of
the reference keypoints have a counterpart.

    uv run python scripts/compare_sift.py <ours.db> <reference.db>
"""

import argparse
import sqlite3
import sys
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from numpy.typing import NDArray
from scipy.spatial import cKDTree

RADIUS_PX = 0.5
MAX_ANGLE = np.deg2rad(10)
MAX_LOG_SCALE = np.log(1.1)
NEIGHBOURS = 8  # Keypoints sharing a position: a few scales and orientations at most.
REQUIRED = 0.99

Floats = NDArray[np.float32]
Bytes = NDArray[np.uint8]


@dataclass(frozen=True)
class Features:
    xy: Floats
    scale: Floats
    angle: Floats
    descriptors: Bytes


def read_features(database: Path) -> dict[str, Features]:
    """Features by image name. Keypoints are x, y and a 2x2 affine shape (a11, a12, a21, a22)."""
    features: dict[str, Features] = {}
    with closing(sqlite3.connect(f"{database.resolve().as_uri()}?mode=ro", uri=True)) as connection:
        rows = connection.execute(
            "SELECT name, k.rows, k.cols, k.data, d.rows, d.cols, d.data FROM images"
            " JOIN keypoints k USING (image_id) JOIN descriptors d USING (image_id)"
        )
        for name, count, cols, keypoints, descriptor_count, descriptor_cols, descriptors in rows:
            if cols != 6 or descriptor_cols != 128 or count != descriptor_count:
                raise ValueError(f"{database}: unexpected feature layout for {name}")
            k = np.frombuffer(keypoints or b"", np.float32).reshape(count, cols)
            features[name] = Features(
                xy=k[:, :2],
                scale=(np.hypot(k[:, 2], k[:, 4]) + np.hypot(k[:, 3], k[:, 5])) / 2,
                angle=np.arctan2(k[:, 4], k[:, 2]),
                descriptors=np.frombuffer(descriptors or b"", np.uint8).reshape(count, 128),
            )
    return features


@dataclass(frozen=True)
class Pairing:
    near: int  # Reference keypoints with a keypoint within RADIUS_PX.
    position: Floats  # Distances of the pairs that also agree in orientation and scale.
    descriptor: Floats


def pair(ours: Features, reference: Features) -> Pairing:
    empty = np.empty(0, np.float32)
    if len(ours.xy) == 0 or len(reference.xy) == 0:
        return Pairing(0, empty, empty)
    distance, index = cKDTree(ours.xy).query(reference.xy, k=NEIGHBOURS, distance_upper_bound=RADIUS_PX)
    found = np.isfinite(distance)
    index = np.where(found, index, 0)
    turn = ours.angle[index] - reference.angle[:, None]
    turn = np.abs((turn + np.pi) % (2 * np.pi) - np.pi)
    stretch = np.abs(np.log(ours.scale[index] / reference.scale[:, None]))
    disagreement = np.where(found, turn / MAX_ANGLE + stretch / MAX_LOG_SCALE, np.inf)
    rows = np.arange(len(reference.xy))
    best = disagreement.argmin(1)
    agrees = found[rows, best] & (turn[rows, best] < MAX_ANGLE) & (stretch[rows, best] < MAX_LOG_SCALE)
    chosen = index[rows, best][agrees]
    return Pairing(
        near=int(found.any(1).sum()),
        position=distance[rows, best][agrees].astype(np.float32),
        descriptor=np.linalg.norm(
            ours.descriptors[chosen].astype(np.float32) - reference.descriptors[agrees], axis=1),
    )


def report(label: str, ours: dict[str, Features], reference: dict[str, Features]) -> float:
    pairs = {name: pair(ours[name], reference[name]) for name in sorted(reference)}
    total = sum(len(f.xy) for f in reference.values())
    missing = total - sum(p.near for p in pairs.values())
    position = np.concatenate([p.position for p in pairs.values()])
    descriptor = np.concatenate([p.descriptor for p in pairs.values()])
    worst = min(pairs, key=lambda name: pairs[name].near / max(len(reference[name].xy), 1))
    print(f"{label}: {total:,} keypoints")
    print(f"  without one within {RADIUS_PX} px: {missing:,}; same orientation and scale: {len(position) / total:.4%}")
    print(f"  position difference px: median {np.median(position):.4f}, p95 {np.percentile(position, 95):.4f}")
    print(f"  descriptor distance: median {np.median(descriptor):.2f}, p95 {np.percentile(descriptor, 95):.2f}")
    print(f"  worst image: {worst}, {pairs[worst].near} of {len(reference[worst].xy)}")
    return 1 - missing / total


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ours", type=Path)
    parser.add_argument("reference", type=Path)
    args = parser.parse_args()
    ours, reference = read_features(args.ours), read_features(args.reference)
    if ours.keys() != reference.keys():
        raise SystemExit(f"different images: {len(ours.keys() ^ reference.keys())} are in one database only")
    near = report("reference found in ours", ours, reference)
    report("ours found in reference", reference, ours)
    return 0 if near >= REQUIRED else 1


if __name__ == "__main__":
    sys.exit(main())
