"""Writes monocular depth maps for a COLMAP dataset, aligned to its sparse points, for Brush's depth loss.

For every registered image, Depth Anything V2 predicts relative inverse depth, which is mapped to
the COLMAP model's inverse depth with a per-image scale and offset fitted robustly on the sparse
points the image observes (median and mean absolute deviation, as graphdeco-inria's
`utils/make_depth_scale.py`). The result is written as single-channel float32 TIFF, depth in model
units and 0 where invalid, at the image's own resolution, under `<out>/depth/<image path>.tiff`,
the layout Brush's `find_depth_path` looks for. Images and the sparse model are hard-linked into
`<out>` so the source dataset is left untouched. A per-image fit report goes to `<out>/depth_fit.tsv`.

    uv run python scripts/mono_depth.py <dataset> <out> [--model depth-anything/Depth-Anything-V2-Large-hf]
"""

import argparse
import os
import struct
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import torch
from numpy.typing import NDArray
from PIL import Image
from transformers import AutoImageProcessor, AutoModelForDepthEstimation

MIN_POINTS = 20  # fewer sparse observations than this and the fit is not trusted


@dataclass(frozen=True)
class View:
    name: str  # path relative to images/, as COLMAP stores it
    rotation: NDArray[np.float64]  # world-to-camera
    translation: NDArray[np.float64]
    xys: NDArray[np.float64]  # [K, 2] observed pixel positions
    point_ids: NDArray[np.int64]  # [K], -1 when not triangulated


def pick_device() -> str:
    if torch.cuda.is_available():
        return "cuda"
    if torch.backends.mps.is_available():
        return "mps"
    return "cpu"


def quat_to_rotation(w: float, x: float, y: float, z: float) -> NDArray[np.float64]:
    return np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
        [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
        [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)],
    ])


def read_images(path: Path) -> list[View]:
    """Registered images of a COLMAP images.bin with their 2D observations."""
    data = path.read_bytes()
    (count,), offset = struct.unpack_from("<Q", data, 0), 8
    views: list[View] = []
    for _ in range(count):
        _, w, x, y, z, tx, ty, tz, _ = struct.unpack_from("<I7dI", data, offset)
        offset += 64
        end = data.index(b"\0", offset)
        name = data[offset:end].decode()
        offset = end + 1
        (n,) = struct.unpack_from("<Q", data, offset)
        offset += 8
        obs = np.frombuffer(data, dtype=np.dtype([("x", "<f8"), ("y", "<f8"), ("id", "<i8")]), count=n, offset=offset)
        offset += n * 24
        views.append(View(
            name=name,
            rotation=quat_to_rotation(w, x, y, z),
            translation=np.array([tx, ty, tz]),
            xys=np.stack([obs["x"], obs["y"]], axis=1),
            point_ids=obs["id"].astype(np.int64),
        ))
    return views


def read_points(path: Path) -> dict[int, NDArray[np.float64]]:
    """Positions of a COLMAP points3D.bin, keyed by point id."""
    data = path.read_bytes()
    (count,), offset = struct.unpack_from("<Q", data, 0), 8
    points: dict[int, NDArray[np.float64]] = {}
    for _ in range(count):
        pid, x, y, z = struct.unpack_from("<Q3d", data, offset)
        offset += 8 + 24 + 3 + 8  # id, xyz, rgb, error
        (track,) = struct.unpack_from("<Q", data, offset)
        offset += 8 + track * 8
        points[pid] = np.array([x, y, z])
    return points


def sparse_inverse_depth(
    view: View, points: dict[int, NDArray[np.float64]], width: int, height: int
) -> tuple[NDArray[np.int64], NDArray[np.int64], NDArray[np.float64]]:
    """Pixel rows, columns and model-space inverse depth of the sparse points the view observes."""
    keep = view.point_ids >= 0
    xyz = np.stack([points[int(i)] for i in view.point_ids[keep]]) if keep.any() else np.zeros((0, 3))
    z = (xyz @ view.rotation.T + view.translation)[:, 2]
    cols = np.floor(view.xys[keep, 0]).astype(np.int64)
    rows = np.floor(view.xys[keep, 1]).astype(np.int64)
    valid = (z > 0) & (cols >= 0) & (cols < width) & (rows >= 0) & (rows < height)
    return rows[valid], cols[valid], 1.0 / z[valid]


def robust_affine(source: NDArray[np.float64], target: NDArray[np.float64]) -> tuple[float, float]:
    """Scale and offset with target ≈ scale * source + offset, from medians and mean absolute deviations."""
    t_src, t_tgt = np.median(source), np.median(target)
    s_src, s_tgt = np.mean(np.abs(source - t_src)), np.mean(np.abs(target - t_tgt))
    scale = s_tgt / s_src
    return float(scale), float(t_tgt - t_src * scale)


def link_tree(src: Path, dst: Path) -> None:
    """Hard-links every file of src under dst, keeping relative paths."""
    for root, _, files in os.walk(src):
        target = dst / Path(root).relative_to(src)
        target.mkdir(parents=True, exist_ok=True)
        for f in files:
            if not (target / f).exists():
                os.link(Path(root) / f, target / f)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dataset", type=Path, help="folder with images/ and sparse/0")
    parser.add_argument("out", type=Path)
    parser.add_argument("--model", default="depth-anything/Depth-Anything-V2-Large-hf")
    args = parser.parse_args()

    sparse = args.dataset / "sparse" / "0"
    views = read_images(sparse / "images.bin")
    points = read_points(sparse / "points3D.bin")
    print(f"{len(views)} images, {len(points)} points", flush=True)

    link_tree(args.dataset / "images", args.out / "images")
    link_tree(sparse, args.out / "sparse" / "0")

    device = pick_device()
    processor = AutoImageProcessor.from_pretrained(args.model)
    model = AutoModelForDepthEstimation.from_pretrained(args.model).to(device).eval()
    print(f"{args.model} on {device}", flush=True)

    report = ["name\tpoints\tscale\toffset\tmedian_rel_err\tmedian_depth\tvalid_fraction"]
    skipped = 0
    started = time.monotonic()
    for i, view in enumerate(sorted(views, key=lambda v: v.name)):
        image = Image.open(args.dataset / "images" / view.name).convert("RGB")
        width, height = image.size
        inputs = processor(images=image, return_tensors="pt").to(device)
        with torch.inference_mode():
            predicted = model(**inputs).predicted_depth  # [1, h, w], relative inverse depth
        mono = torch.nn.functional.interpolate(
            predicted[:, None], size=(height, width), mode="bicubic", align_corners=False
        )[0, 0].float().cpu().numpy().astype(np.float64)

        rows, cols, inv_sparse = sparse_inverse_depth(view, points, width, height)
        if len(inv_sparse) < MIN_POINTS:
            skipped += 1
            report.append(f"{view.name}\t{len(inv_sparse)}\t\t\t\t\t0")
            continue
        scale, offset = robust_affine(mono[rows, cols], inv_sparse)
        inv = scale * mono + offset
        depth = np.where(inv > 0, 1.0 / np.maximum(inv, 1e-12), 0.0).astype(np.float32)

        sampled = depth[rows, cols].astype(np.float64)
        rel_err = np.abs(sampled * inv_sparse - 1.0)  # |d_mono - d_sfm| / d_sfm
        target = args.out / "depth" / f"{view.name}.tiff"
        target.parent.mkdir(parents=True, exist_ok=True)
        Image.fromarray(depth, mode="F").save(target)
        report.append(
            f"{view.name}\t{len(inv_sparse)}\t{scale:.6g}\t{offset:.6g}\t{np.median(rel_err):.4f}"
            f"\t{np.median(1.0 / inv_sparse):.4f}\t{(depth > 0).mean():.4f}"
        )
        if i % 50 == 0:
            print(f"{i}/{len(views)} {view.name} rel_err {np.median(rel_err):.3f} "
                  f"({time.monotonic() - started:.0f} s)", flush=True)

    (args.out / "depth_fit.tsv").write_text("\n".join(report) + "\n")
    print(f"done in {time.monotonic() - started:.0f} s, {skipped} images without a depth map", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
