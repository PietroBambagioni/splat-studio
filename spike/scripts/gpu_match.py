"""Exhaustive SIFT matching on the GPU, reproducing COLMAP 4.2.1's CPU brute-force
matcher (SiftMatching.cpu_brute_force_matcher=1).

Reads descriptors from a COLMAP database and writes the raw matches into its `matches`
table. Run `colmap geometric_verifier` afterwards (multi-threaded); `matches_importer`
is avoided because it loads text match lists on a single thread (~10 min for 1.9M matches).

Matching rule (colmap/feature/sift.cc, FindBestMatchesOneWayBruteForce):
    dot   = <d1, d2> on uint8 descriptors; exact in float32 since every partial sum
            stays far below 2**24
    angle = acos(min(dot / 512**2, 1))
    the best candidate is kept if dot > 0, angle <= max_distance and
    angle < max_ratio * second_best_angle; with cross-check only mutual matches survive.
Pairs with fewer than 15 matches are dropped, as COLMAP does (TwoViewGeometry.min_num_inliers).

Run from the spike/ uv project:
    uv run scripts/gpu_match.py <database.db>
"""

import argparse
import sqlite3
import sys
import time
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import torch

SIFT_DIM = 128
SIFT_DESCRIPTOR_TYPE = 0  # `descriptors.type` for uint8 SIFT in COLMAP 4.x
INV_SQ_DESCRIPTOR_NORM = 1.0 / (512 * 512)
MAX_NUM_IMAGES = 2147483647  # COLMAP pair_id = image_id1 * MAX_NUM_IMAGES + image_id2, id1 < id2
MAX_QUEUED_ELEMENTS = 1 << 28  # distance-matrix entries queued on the GPU before a sync (~1 GiB fp32)
# Descriptor counts are padded with zero rows to a multiple of this. On MPS every new tensor
# shape compiles new kernels, and unpadded nearly every pair has its own shape. A zero row
# has dot product 0 with everything, so it never wins (best must be > 0) and never raises
# the second best above COLMAP's zero initialisation: the matches do not change.
ROW_PADDING = 512


@dataclass(frozen=True)
class Image:
    image_id: int
    num_features: int
    descriptors: torch.Tensor  # (num_features padded to ROW_PADDING, 128) float32 on the matching device


PairResult = tuple[Image, torch.Tensor, torch.Tensor]  # (image_b, idx into b per row of a, keep mask)


def select_device() -> torch.device:
    if torch.cuda.is_available():
        return torch.device("cuda")
    if torch.backends.mps.is_available():
        return torch.device("mps")
    return torch.device("cpu")


def load_images(conn: sqlite3.Connection, device: torch.device) -> list[Image]:
    rows = conn.execute(
        "SELECT i.image_id, i.name, d.type, d.rows, d.cols, d.data "
        "FROM images i LEFT JOIN descriptors d ON d.image_id = i.image_id "
        "ORDER BY i.image_id"
    ).fetchall()

    images: list[Image] = []
    for image_id, name, desc_type, n, cols, blob in rows:
        if not n:
            desc = np.empty((0, SIFT_DIM), dtype=np.uint8)
        elif desc_type != SIFT_DESCRIPTOR_TYPE or cols != SIFT_DIM:
            raise ValueError(f"{name}: expected uint8 SIFT descriptors, got type={desc_type} cols={cols}")
        else:
            desc = np.frombuffer(blob, dtype=np.uint8).reshape(n, cols)
        padded = np.zeros((-(-desc.shape[0] // ROW_PADDING) * ROW_PADDING, SIFT_DIM), dtype=np.float32)
        padded[: desc.shape[0]] = desc
        tensor = torch.from_numpy(padded).to(device)
        images.append(Image(image_id=image_id, num_features=desc.shape[0], descriptors=tensor))
    return images


def best_along(
    dots: torch.Tensor, dim: int, max_ratio: float, max_distance: float
) -> tuple[torch.Tensor, torch.Tensor]:
    """Best match along `dim` of `dots`, and whether it passes the distance and ratio tests.

    Two max reductions instead of topk (much slower on MPS). The second best excludes only
    the argmax entry, so a tie for the best gives second == best and fails the ratio test,
    as in COLMAP. Dot products are >= 0, so clamping the -1 sentinel to 0 reproduces
    COLMAP's zero-initialised second best when there is a single candidate.
    """
    best, best_idx = dots.max(dim=dim)
    second = dots.scatter(dim, best_idx.unsqueeze(dim), -1.0).max(dim=dim).values.clamp(min=0.0)
    best_angle = torch.acos(torch.clamp(best * INV_SQ_DESCRIPTOR_NORM, max=1.0))
    second_angle = torch.acos(torch.clamp(second * INV_SQ_DESCRIPTOR_NORM, max=1.0))
    valid = (best > 0) & (best_angle <= max_distance) & (best_angle < max_ratio * second_angle)
    return best_idx, valid


def match_pair(
    d1: torch.Tensor, d2: torch.Tensor, max_ratio: float, max_distance: float
) -> tuple[torch.Tensor, torch.Tensor]:
    """Mutual matches as (index into d2 for every row of d1, keep mask), both of length len(d1)."""
    dots = d1 @ d2.T
    idx12, ok12 = best_along(dots, 1, max_ratio, max_distance)
    idx21, ok21 = best_along(dots, 0, max_ratio, max_distance)
    rows = torch.arange(d1.shape[0], device=d1.device)
    keep = ok12 & ok21[idx12] & (idx21[idx12] == rows)
    return idx12, keep


def store_matches(conn: sqlite3.Connection, image_a: Image, batch: list[PairResult], min_num_matches: int) -> int:
    """Copy a batch of pair results to the host (one sync) and insert them; returns the match count."""
    idx = torch.stack([r[1] for r in batch]).cpu().numpy()
    keep = torch.stack([r[2] for r in batch]).cpu().numpy()
    num_matches = 0
    for (image_b, _, _), idx_b, keep_b in zip(batch, idx, keep, strict=True):
        rows = np.flatnonzero(keep_b)
        if rows.size < max(min_num_matches, 1):
            continue
        num_matches += rows.size
        data = np.column_stack([rows, idx_b[rows]]).astype(np.uint32)
        pair_id = image_a.image_id * MAX_NUM_IMAGES + image_b.image_id
        conn.execute(
            "INSERT INTO matches (pair_id, rows, cols, data) VALUES (?, ?, 2, ?)",
            (pair_id, data.shape[0], data.tobytes()),
        )
    return num_matches


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("database", type=Path, help="COLMAP database with extracted features and no matches")
    parser.add_argument("--max-ratio", type=float, default=0.8)
    parser.add_argument("--max-distance", type=float, default=0.7)
    parser.add_argument(
        "--min-num-matches",
        type=int,
        default=15,
        help="drop pairs with fewer matches; COLMAP does the same with TwoViewGeometry.min_num_inliers",
    )
    args = parser.parse_args()

    if not args.database.is_file():
        parser.error(f"no such database: {args.database}")

    device = select_device()
    with closing(sqlite3.connect(args.database)) as conn:
        (existing,) = conn.execute("SELECT count(*) FROM matches").fetchone()
        if existing:
            parser.error(f"{args.database} already has {existing} rows in `matches`; use a features-only database")
        images = load_images(conn, device)
        print(f"device: {device}  images: {len(images)}", flush=True)

        start = time.perf_counter()
        num_pairs = 0
        num_matches = 0
        # Single transaction: an interrupted run leaves the matches table empty, never half-written.
        with conn:
            for a, image_a in enumerate(images):
                others = [b for b in images[a + 1 :] if b.num_features > 0]
                if image_a.num_features == 0 or not others:
                    continue
                batch: list[PairResult] = []
                queued = 0
                for image_b in others:
                    idx12, keep = match_pair(
                        image_a.descriptors, image_b.descriptors, args.max_ratio, args.max_distance
                    )
                    batch.append((image_b, idx12, keep))
                    queued += image_a.descriptors.shape[0] * image_b.descriptors.shape[0]
                    # GPU work is asynchronous: every queued pair keeps its distance matrices
                    # allocated until it runs, so sync before the queue outgrows memory.
                    if queued >= MAX_QUEUED_ELEMENTS:
                        num_matches += store_matches(conn, image_a, batch, args.min_num_matches)
                        num_pairs += len(batch)
                        batch, queued = [], 0
                if batch:
                    num_matches += store_matches(conn, image_a, batch, args.min_num_matches)
                    num_pairs += len(batch)
                print(f"image {a + 1}/{len(images)}  pairs={num_pairs}  matches={num_matches}", flush=True)

    elapsed = time.perf_counter() - start
    print(f"done: {num_pairs} pairs, {num_matches} matches in {elapsed:.1f} s on {device}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
