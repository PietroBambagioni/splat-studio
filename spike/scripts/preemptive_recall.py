"""How well preemptive matching finds the verified pairs of an exhaustive COLMAP database.

Preemptive matching (Wu, "Towards linear-time incremental structure from motion", 3DV 2013): match
only the h largest-scale features of each image, and match a pair in full only if at least t of
them match. Here every pair is matched on its top-h features with COLMAP's brute-force rule (the
rule of `GPUMatcher`: angle = acos(dot / 512^2), best angle <= 0.7 and < 0.8 x the second best,
mutual), and the pairs at or above each t are compared with the pairs `geometric_verifier` kept
(at least 15 inliers). Sequential pairs (overlap 10, as `SfMStep`) are matched in full anyway, so
recall is also given for the candidates joined with them. Far pairs are more than --far frames
apart in name order: the loop closures sequential matching misses.

    uv run python scripts/preemptive_recall.py <database.db> [--features 128 256 512]
        [--write-pairs H T FILE]   # pair ids of the candidates for h = H, t = T, one per line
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
THRESHOLDS = [2, 3, 4, 5, 6, 8, 10, 15]


def device() -> torch.device:
    if torch.cuda.is_available():
        return torch.device("cuda")
    if torch.backends.mps.is_available():
        return torch.device("mps")
    return torch.device("cpu")


def load(path: Path) -> tuple[list[int], list[str], list[NDArray[np.float32]], list[NDArray[np.uint8]]]:
    """Image ids and names in byte order of the names, with their keypoints and descriptors."""
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    images = sorted(db.execute("SELECT image_id, name FROM images"), key=lambda row: row[1].encode())
    keypoints = {i: (r, c, d) for i, r, c, d in db.execute("SELECT image_id, rows, cols, data FROM keypoints")}
    descriptors = {i: (r, c, d) for i, r, c, d in db.execute("SELECT image_id, rows, cols, data FROM descriptors")}
    ids = [image_id for image_id, _ in images]
    kps = [np.frombuffer(keypoints[i][2], np.float32).reshape(keypoints[i][0], keypoints[i][1]) for i in ids]
    descs = [np.frombuffer(descriptors[i][2], np.uint8).reshape(descriptors[i][0], descriptors[i][1]) for i in ids]
    return ids, [name for _, name in images], kps, descs


def top_scale(kps: list[NDArray[np.float32]], descs: list[NDArray[np.uint8]], h: int) -> torch.Tensor:
    """The descriptors of each image's h largest-scale features, zero-padded: (images, h, 128)."""
    out = np.zeros((len(descs), h, 128), np.float32)
    for n, (k, d) in enumerate(zip(kps, descs, strict=True)):
        scale = np.sqrt(np.abs(k[:, 2] * k[:, 5] - k[:, 3] * k[:, 4]))  # affine shape a11 a12 a21 a22
        top = np.argsort(-scale, kind="stable")[:h]
        out[n, : len(top)] = d[top]
    return torch.from_numpy(out)


def best(s: torch.Tensor, dim: int) -> torch.Tensor:
    """Index of the best candidate along `dim` where COLMAP's test passes, else -1."""
    first, index = s.max(dim)
    second = s.scatter(dim, index.unsqueeze(dim), -1.0).max(dim).values
    angle1 = torch.acos(torch.clamp(first / 512.0**2, max=1.0))
    angle2 = torch.acos(torch.clamp(second / 512.0**2, max=1.0))
    passes = (first > 0) & (angle1 <= 0.7) & (angle1 < 0.8 * angle2)
    return torch.where(passes, index, -1)


def match_counts(features: torch.Tensor, dev: torch.device, chunk: int = 256) -> NDArray[np.int32]:
    """Mutual matches of every pair on the given features: (images, images), upper triangle."""
    n, h, _ = features.shape
    counts = np.zeros((n, n), np.int32)
    f = features.to(dev)
    rows = torch.arange(h, device=dev)
    for a in range(n - 1):
        for start in range(a + 1, n, chunk):
            others = f[start : min(start + chunk, n)]
            s = torch.einsum("id,mjd->mij", f[a], others)  # (pairs, h of a, h of b)
            for_a = best(s, 2)  # (pairs, h): best of b for each feature of a
            for_b = best(s, 1)  # (pairs, h): best of a for each feature of b
            back = torch.gather(for_b, 1, for_a.clamp(min=0))
            mutual = ((for_a >= 0) & (back == rows)).sum(1)
            counts[a, start : start + len(others)] = mutual.cpu().numpy()
    return counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("database", type=Path)
    parser.add_argument("--features", type=int, nargs="+", default=[128, 256, 512])
    parser.add_argument("--far", type=int, default=50)
    parser.add_argument("--overlap", type=int, default=10)
    parser.add_argument("--write-pairs", nargs=3, metavar=("H", "T", "FILE"))
    args = parser.parse_args()

    ids, names, kps, descs = load(args.database)
    n = len(ids)
    index = {image_id: k for k, image_id in enumerate(ids)}
    db = sqlite3.connect(f"file:{args.database}?mode=ro", uri=True)
    verified: dict[tuple[int, int], int] = {}
    for pair, inliers in db.execute("SELECT pair_id, rows FROM two_view_geometries WHERE rows >= 15"):
        second = pair % MAX_IMAGES
        a, b = sorted((index[(pair - second) // MAX_IMAGES], index[second]))
        verified[(a, b)] = inliers
    raw = sum(1 for _ in db.execute("SELECT pair_id FROM matches"))
    sequential = {(i, i + (1 << k)) for i in range(n) for k in range(args.overlap) if i + (1 << k) < n}
    far = {p for p in verified if p[1] - p[0] > args.far}
    print(f"{n} images, {n * (n - 1) // 2} pairs, {raw} with 15+ raw matches, {len(verified)} verified, "
          f"{len(far)} of them more than {args.far} frames apart; {len(sequential)} sequential pairs")
    print("features: median per image", int(np.median([len(d) for d in descs])))

    dev = device()
    write = (int(args.write_pairs[0]), int(args.write_pairs[1]), Path(args.write_pairs[2])) if args.write_pairs else None
    for h in sorted(set(args.features) | ({write[0]} if write else set())):
        started = time.perf_counter()
        counts = match_counts(top_scale(kps, descs, h), dev)
        seconds = time.perf_counter() - started
        print(f"\nh = {h}: {seconds:.0f} s on {dev.type}; cost of a pass ~ {(h / 5634) ** 2:.2%} of full matching")
        print("t | candidates | + sequential | verified kept | far kept | far kept, 100+ inliers")
        strong = {p for p in far if verified[p] >= 100}
        for t in THRESHOLDS:
            a_idx, b_idx = np.nonzero(np.triu(counts >= t, 1))
            candidates = set(zip(a_idx.tolist(), b_idx.tolist(), strict=True))
            union = candidates | sequential
            kept = len([p for p in verified if p in union])
            kept_far = len([p for p in far if p in union])
            kept_strong = len([p for p in strong if p in union])
            print(f"{t} | {len(candidates)} | {len(union)} | {kept / len(verified):.1%} | "
                  f"{kept_far / max(len(far), 1):.1%} | {kept_strong / max(len(strong), 1):.1%} of {len(strong)}")
            if write and write[0] == h and write[1] == t:
                write[2].write_text("".join(
                    f"{min(ids[a], ids[b]) * MAX_IMAGES + max(ids[a], ids[b])}\n" for a, b in sorted(candidates)))
                print(f"wrote {len(candidates)} pair ids to {write[2]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
