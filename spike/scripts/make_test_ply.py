"""Write a synthetic 3D Gaussian Splatting PLY (standard INRIA layout, SH degree 3).

Gaussians are spread over a few blobs with random colors and opacities, so the file
exercises loading, rendering, sorting and editing like a real trained scene of the same size.

Run from the spike/ uv project:
    uv run scripts/make_test_ply.py <output.ply> --count 3000000
"""

import argparse
import sys
from pathlib import Path

import numpy as np

SH_C0 = 0.28209479177387814
NUM_REST = 45  # SH degree 3: 15 coefficients x 3 channels


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path)
    parser.add_argument("--count", type=int, default=3_000_000)
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args()
    if args.output.exists():
        parser.error(f"{args.output} already exists")

    rng = np.random.default_rng(args.seed)
    n = args.count
    names = (
        ["x", "y", "z", "nx", "ny", "nz", "f_dc_0", "f_dc_1", "f_dc_2"]
        + [f"f_rest_{i}" for i in range(NUM_REST)]
        + ["opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"]
    )
    data = np.zeros(n, dtype=[(name, "<f4") for name in names])

    centers = rng.uniform(-3, 3, size=(8, 3))
    blob = rng.integers(0, len(centers), size=n)
    xyz = centers[blob] + rng.normal(0, 0.6, size=(n, 3))
    data["x"], data["y"], data["z"] = xyz.T

    rgb = np.clip(rng.uniform(0, 1, size=(len(centers), 3))[blob] + rng.normal(0, 0.1, size=(n, 3)), 0, 1)
    for c in range(3):
        data[f"f_dc_{c}"] = (rgb[:, c] - 0.5) / SH_C0
    for i in range(NUM_REST):
        data[f"f_rest_{i}"] = rng.normal(0, 0.02, size=n)

    data["opacity"] = rng.normal(0, 2, size=n)  # logit; a share of splats is nearly transparent
    for i in range(3):
        data[f"scale_{i}"] = np.log(rng.uniform(0.005, 0.03, size=n))
    quat = rng.normal(size=(n, 4))
    quat /= np.linalg.norm(quat, axis=1, keepdims=True)
    for i in range(4):
        data[f"rot_{i}"] = quat[:, i]

    header = "\n".join(
        ["ply", "format binary_little_endian 1.0", f"element vertex {n}"]
        + [f"property float {name}" for name in names]
        + ["end_header", ""]
    )
    with args.output.open("wb") as f:
        f.write(header.encode("ascii"))
        f.write(data.tobytes())
    print(f"wrote {n} gaussians, {args.output.stat().st_size / 2**20:.0f} MiB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
