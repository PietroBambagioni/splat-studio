"""Rejects the raw-match pairs of a COLMAP database that share no epipolar geometry, on the GPU.

`geometric_verifier` runs all its RANSAC trials on such a pair, about ten times the cost of a good one. A pair
that passes it has 15 inliers to an epipolar geometry, so also to a fundamental matrix. Here each pair
gets fundamental matrices from random 7-point samples, in float32 as Metal needs, and is rejected when
none reaches --threshold inliers (squared Sampson error up to 16 px^2, COLMAP's threshold). Pairs with
more than --max-matches raw matches are kept without a test. See `METAL_MATCHING.md`.

    uv run python scripts/pair_filter.py <database.db>           # compares with its verified pairs, if any
    uv run python scripts/pair_filter.py <copy.db> --delete      # deletes the rejected pairs' matches
"""

import argparse
import math
import sqlite3
import sys
import time
from pathlib import Path

import numpy as np
import torch
from numpy.typing import NDArray

MAX_IMAGES = 2_147_483_647  # COLMAP's kMaxNumImages: pair_id = id1 * MAX_IMAGES + id2, id1 < id2.
MAX_SQUARED_ERROR = 16.0
Pair = tuple[int, NDArray[np.float32], NDArray[np.float32]]  # pair id, matched points in each image


def device() -> torch.device:
    if torch.cuda.is_available():
        return torch.device("cuda")
    if torch.backends.mps.is_available():
        return torch.device("mps")
    return torch.device("cpu")


def load(db: sqlite3.Connection, max_matches: int) -> list[Pair]:
    """The pairs with at most `max_matches` raw matches, fewest first."""
    points = {
        image: np.frombuffer(data, np.float32).reshape(rows, cols)[:, :2]
        for image, rows, cols, data in db.execute("SELECT image_id, rows, cols, data FROM keypoints WHERE rows > 0")
    }
    pairs: list[Pair] = []
    query = "SELECT pair_id, rows, data FROM matches WHERE rows BETWEEN 7 AND ? ORDER BY rows"
    for pair, rows, data in db.execute(query, (max_matches,)):
        second = pair % MAX_IMAGES
        matches = np.frombuffer(data, np.uint32).reshape(rows, 2)
        pairs.append((pair, points[(pair - second) // MAX_IMAGES][matches[:, 0]], points[second][matches[:, 1]]))
    return pairs


def null_space(m: torch.Tensor) -> torch.Tensor:
    """(n, 7, 9) -> (n, 9, 2): Gauss-Jordan elimination with row pivoting."""
    m = m.clone()
    n = torch.arange(len(m), device=m.device)
    for column in range(7):
        pivot = m[:, column:, column].abs().argmax(1) + column
        row = m[n, pivot].clone()
        m[n, pivot] = m[:, column].clone()
        row = row / row[:, column : column + 1]
        m[:, column] = row
        factor = m[:, :, column].clone()
        factor[:, column] = 0
        m = m - factor[:, :, None] * row[:, None, :]
    basis = torch.zeros(len(m), 9, 2, device=m.device)
    basis[:, :7] = -m[:, :, 7:]
    basis[:, 7, 0] = basis[:, 8, 1] = 1
    return basis / basis.norm(dim=1, keepdim=True)


def determinant(f: torch.Tensor) -> torch.Tensor:
    return (f[:, 0] * torch.linalg.cross(f[:, 1], f[:, 2])).sum(1)


def cubic_roots(a: torch.Tensor, b: torch.Tensor, c: torch.Tensor, d: torch.Tensor) -> torch.Tensor:
    """Real roots of ax^3 + bx^2 + cx + d, (n, 3), NaN where there is only one."""
    b, c, d = b / a, c / a, d / a
    q = (b * b - 3 * c) / 9
    r = (2 * b**3 - 9 * b * c + 27 * d) / 54
    angle = torch.acos((r / torch.sqrt(q.clamp(min=1e-30) ** 3)).clamp(-1, 1))
    size = -2 * torch.sqrt(q.clamp(min=0))
    three = torch.stack([size * torch.cos((angle + 2 * math.pi * k) / 3) - b / 3 for k in (0, 1, -1)], 1)
    s = -torch.sign(r) * (r.abs() + torch.sqrt((r * r - q**3).clamp(min=0))) ** (1 / 3)
    single = s + torch.where(s == 0, torch.zeros_like(s), q / s) - b / 3
    missing = torch.full_like(single, float("nan"))
    return torch.where((r * r < q**3)[:, None], three, torch.stack([single, missing, missing], 1))


def best_inliers(pairs: list[Pair], trials: int, dev: torch.device, batch: int = 64) -> NDArray[np.int64]:
    """The most inliers any of `trials` 7-point samples gives each pair."""
    best: list[int] = []
    for start in range(0, len(pairs), batch):
        chunk = pairs[start : start + batch]
        size, width = len(chunk), max(len(points) for _, points, _ in chunk)
        width = (width + 31) // 32 * 32  # few distinct shapes: MPS compiles a kernel for each
        x1, x2 = np.ones((size, width, 3), np.float32), np.ones((size, width, 3), np.float32)
        counts, limits = np.zeros(size, np.float32), np.zeros(size, np.float32)
        for i, (_, a, b) in enumerate(chunk):
            a, b = a - a.mean(0), b - b.mean(0)
            # One scale for both images, so the Sampson error only changes unit.
            scale = math.sqrt(2) / max(np.linalg.norm(a, axis=1).mean(), np.linalg.norm(b, axis=1).mean(), 1e-6)
            x1[i, : len(a), :2], x2[i, : len(a), :2] = a * scale, b * scale
            counts[i], limits[i] = len(a), MAX_SQUARED_ERROR * scale**2
        p1, p2 = torch.from_numpy(x1).to(dev), torch.from_numpy(x2).to(dev)
        count, limit = torch.from_numpy(counts).to(dev), torch.from_numpy(limits).to(dev)
        used = torch.arange(width, device=dev)[None] < count[:, None]

        sample = (torch.rand(size, trials, 7, device=dev) * count[:, None, None]).long()
        index = torch.arange(size, device=dev)[:, None, None]
        rows = (p2[index, sample][..., :, None] * p1[index, sample][..., None, :]).reshape(size * trials, 7, 9)
        basis = null_space(rows)
        f0, f1 = basis[..., 0].reshape(-1, 3, 3), basis[..., 1].reshape(-1, 3, 3)
        # det(x f0 + f1) is a cubic in x, fixed by its values at 0, 1, -1 and its leading term.
        lead, zero, plus, minus = determinant(f0), determinant(f1), determinant(f0 + f1), determinant(f1 - f0)
        x = cubic_roots(lead, (plus + minus) / 2 - zero, (plus - minus) / 2 - lead, zero)
        f = x[:, :, None, None] * f0[:, None] + f1[:, None]
        f = (f / f.flatten(2).norm(dim=2)[..., None, None]).reshape(size, trials * 3, 3, 3)

        line2 = torch.einsum("phij,pnj->phni", f, p1)
        line1 = torch.einsum("phji,pnj->phni", f, p2)
        error = torch.einsum("pni,phni->phn", p2, line2) ** 2 / (
            line2[..., :2].square().sum(-1) + line1[..., :2].square().sum(-1))
        best += ((error <= limit[:, None, None]) & used[:, None]).sum(2).max(1).values.tolist()
    return np.array(best, np.int64)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("database", type=Path)
    parser.add_argument("--threshold", type=int, default=14)
    parser.add_argument("--trials", type=int, default=512)
    parser.add_argument("--max-matches", type=int, default=128)
    parser.add_argument("--delete", action="store_true")
    args = parser.parse_args()

    torch.manual_seed(0)
    db = sqlite3.connect(f"file:{args.database}?mode={'rw' if args.delete else 'ro'}", uri=True)
    pairs = load(db, args.max_matches)
    started = time.perf_counter()
    best = best_inliers(pairs, args.trials, device())
    seconds = time.perf_counter() - started
    rejected = {pair for (pair, _, _), inliers in zip(pairs, best, strict=True) if inliers < args.threshold}
    total = db.execute("SELECT COUNT(*) FROM matches WHERE rows >= 15").fetchone()[0]
    print(f"{total} pairs, {len(pairs)} tested in {seconds:.1f} s, {len(rejected)} rejected")

    verified = dict(db.execute("SELECT pair_id, rows FROM two_view_geometries WHERE rows >= 15"))
    if verified:
        lost = sorted(verified[pair] for pair in rejected if pair in verified)
        print(f"verified pairs kept: {len(verified) - len(lost)} of {len(verified)}, "
              f"at most {max(lost, default=0)} inliers in a lost one; "
              f"degenerate pairs rejected: {len(rejected) - len(lost)} of {total - len(verified)}")
    if args.delete:
        db.executemany("DELETE FROM matches WHERE pair_id = ?", ((pair,) for pair in rejected))
        db.commit()
    return 0


if __name__ == "__main__":
    sys.exit(main())
