"""Floater proxy for a trained splat PLY: how many opaque splats sit far from every SfM point.

The spacing of the sparse cloud is the median distance from each SfM point to its nearest
neighbor. A splat with opacity above 0.5 counts as "far" when its nearest SfM point is more than
`--factor` spacings away. The share of far splats is a proxy, not a floater count: walls without
texture have few SfM points, so it is only meaningful when comparing runs on the same model.
It does not read the monocular depth maps, so it does not favor a run trained on them.

    uv run python scripts/floater_proxy.py <sparse/0/points3D.bin> <export.ply> [<export.ply> ...]
"""

import argparse
import struct
import sys
from pathlib import Path

import numpy as np
from numpy.typing import NDArray
from scipy.spatial import cKDTree


def read_points(path: Path) -> NDArray[np.float64]:
    data = path.read_bytes()
    (count,), offset = struct.unpack_from("<Q", data, 0), 8
    xyz = np.empty((count, 3))
    for i in range(count):
        xyz[i] = struct.unpack_from("<3d", data, offset + 8)
        offset += 8 + 24 + 3 + 8
        (track,) = struct.unpack_from("<Q", data, offset)
        offset += 8 + track * 8
    return xyz


def read_ply(path: Path) -> tuple[NDArray[np.float32], NDArray[np.float32]]:
    """Positions and opacity logits of a binary little-endian PLY with only float properties."""
    with path.open("rb") as f:
        names: list[str] = []
        count = 0
        while (line := f.readline().decode().strip()) != "end_header":
            parts = line.split()
            if parts[:2] == ["element", "vertex"]:
                count = int(parts[2])
            elif parts[0] == "property":
                if parts[1] != "float":
                    raise ValueError(f"{path}: unsupported property type {parts[1]}")
                names.append(parts[2])
        data = np.fromfile(f, dtype="<f4", count=count * len(names)).reshape(count, len(names))
    col = {n: i for i, n in enumerate(names)}
    return data[:, [col["x"], col["y"], col["z"]]], data[:, col["opacity"]]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("points", type=Path)
    parser.add_argument("plys", type=Path, nargs="+")
    parser.add_argument("--factor", type=float, default=10.0)
    args = parser.parse_args()

    sparse = read_points(args.points)
    tree = cKDTree(sparse)
    spacing = float(np.median(tree.query(sparse, k=2)[0][:, 1]))
    print(f"{len(sparse)} SfM points, spacing {spacing:.4g}, far beyond {args.factor * spacing:.4g}")
    print("ply\tsplats\topaque\tfar_share\tp99_distance_in_spacings")
    for ply in args.plys:
        means, logits = read_ply(ply)
        opaque = means[logits > 0.0]  # sigmoid > 0.5
        dist = tree.query(opaque, k=1, workers=-1)[0] / spacing
        far = float((dist > args.factor).mean())
        print(f"{ply}\t{len(means)}\t{len(opaque)}\t{far:.4f}\t{np.percentile(dist, 99):.1f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
