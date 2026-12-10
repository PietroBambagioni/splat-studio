"""Poses from LoopMap for a folder of frames, written as a COLMAP dataset Brush can train on.

Runs LoopMap (adaptive stopping, memory-efficient schedule) on the frames at a 512-pixel long
side, then writes `<output>/sparse/0` with one PINHOLE camera per frame scaled to the frames' full
resolution, the frames' own names, and points sampled from LoopMap's depth, plus
`<output>/images` as hard links to the frames. Prints time and memory.

Runs in LoopMap's environment (P3 spike, `spike/tools/loopmap`):

    tools/loopmap/.venv/bin/python -I scripts/loopmap_poses.py <frames> <checkpoint> <output>
"""

import argparse
import os
import struct
import sys
import time
from pathlib import Path

import numpy as np
import torch
from loopmap import LoopMapper, MemoryEfficientInference
from loopmap.inference import load_image_sequence
from numpy.typing import NDArray
from scipy.spatial.transform import Rotation


def pick_device() -> str:
    if torch.cuda.is_available():
        return "cuda"
    return "mps" if torch.backends.mps.is_available() else "cpu"


def write_model(
    folder: Path,
    names: list[str],
    camera_to_world: NDArray[np.float64],
    intrinsics: NDArray[np.float64],
    full_size_hw: tuple[int, int],
    points: NDArray[np.float64],
    colors: NDArray[np.uint8],
) -> None:
    """COLMAP binary model: per-view PINHOLE cameras at full resolution, images without 2D points."""
    folder.mkdir(parents=True)
    height, width = full_size_hw
    world_to_camera = camera_to_world[:, :3, :3].transpose(0, 2, 1)
    quaternions = Rotation.from_matrix(world_to_camera).as_quat()[:, [3, 0, 1, 2]]  # w, x, y, z
    translations = -np.einsum("vij,vj->vi", world_to_camera, camera_to_world[:, :3, 3])
    with (folder / "cameras.bin").open("wb") as cameras, (folder / "images.bin").open("wb") as images:
        cameras.write(struct.pack("<Q", len(names)))
        images.write(struct.pack("<Q", len(names)))
        for index, name in enumerate(names):
            k = intrinsics[index]
            cameras.write(struct.pack("<iiQQ4d", index + 1, 1, width, height, k[0, 0], k[1, 1], k[0, 2], k[1, 2]))
            images.write(struct.pack("<i7di", index + 1, *quaternions[index], *translations[index], index + 1))
            images.write(name.encode() + b"\0" + struct.pack("<Q", 0))
    with (folder / "points3D.bin").open("wb") as out:
        out.write(struct.pack("<Q", len(points)))
        for index, (point, color) in enumerate(zip(points, colors, strict=True)):
            out.write(struct.pack("<Q3d3BdQ", index + 1, *point, *color, 0.0, 0))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("frames", type=Path)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("output", type=Path, help="new folder")
    parser.add_argument("--points", type=int, default=100_000)
    args = parser.parse_args()
    paths = sorted(p for p in args.frames.iterdir() if p.suffix.lower() in {".jpg", ".jpeg", ".png"})
    args.output.mkdir(parents=False, exist_ok=False)

    device = pick_device()
    sequence = load_image_sequence(paths)
    mapper = LoopMapper.from_checkpoint(args.checkpoint, device=device)
    mapper.model.memory_efficient_inference = MemoryEfficientInference()
    start = time.perf_counter()
    looped = mapper.loop(sequence.images)
    result = looped.primary
    if device == "mps":
        torch.mps.synchronize()
    elapsed = time.perf_counter() - start
    memory = torch.mps.driver_allocated_memory() if device == "mps" else torch.cuda.max_memory_allocated() if device == "cuda" else 0
    print(f"{len(paths)} views on {device}: {elapsed:.0f} s, {result.refinement_steps} passes "
          f"(stopped at {looped.stop_step}), {memory / 2**30:.1f} GiB allocated by the driver at the end")

    camera_to_world = result.camera_to_world.cpu().double().numpy()
    intrinsics = result.intrinsics.cpu().double().numpy().copy()
    inference_h, inference_w = sequence.images.shape[2:]
    full_h, full_w = sequence.transforms[0].source_hw
    # LoopMap's intrinsics use integer pixel centers, COLMAP's put the first center at 0.5.
    intrinsics[:, 0, 2] += 0.5
    intrinsics[:, 1, 2] += 0.5
    intrinsics[:, 0] *= full_w / inference_w
    intrinsics[:, 1] *= full_h / inference_h

    world = result.points.cpu().double().numpy().reshape(-1, 3)
    rgb = (sequence.images.permute(0, 2, 3, 1).numpy().reshape(-1, 3) * 255).round().astype(np.uint8)
    finite = np.flatnonzero(np.isfinite(world).all(1))
    pick = np.random.default_rng(0).choice(finite, min(args.points, len(finite)), replace=False)
    write_model(args.output / "sparse/0", [p.name for p in paths], camera_to_world, intrinsics,
                (full_h, full_w), world[pick], rgb[pick])

    (args.output / "images").mkdir()
    for path in paths:
        os.link(path, args.output / "images" / path.name)
    np.savez_compressed(args.output / "loopmap.npz", camera_to_world=camera_to_world,
                        intrinsics=result.intrinsics.cpu().numpy(), names=np.array([p.name for p in paths]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
