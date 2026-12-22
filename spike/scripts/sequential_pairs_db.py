"""Copies a COLMAP database matched exhaustively, keeping only the raw matches of sequential pairs.

The copy is the database a sequential run of `SfMStep` would hand to `geometric_verifier`: the GPU
matcher matches each pair on its own and drops pairs under 15 matches, so a pair's raw matches do
not depend on which other pairs were matched. Pairs as `SfMStep.sequentialPartners` makes them
(COLMAP 4.2.1's quadratic overlap): images in byte order of their names, image i with i + 2^k for
k < overlap. `--keep-pairs` adds the pairs listed in a file, one COLMAP pair id per line (as
`preemptive_recall.py --write-pairs` writes them). Every verified geometry is dropped, so
verification runs again on the copy.

    uv run python scripts/sequential_pairs_db.py <exhaustive.db> <copy.db> [--overlap 10] [--keep-pairs FILE]
"""

import argparse
import sqlite3
import sys
from pathlib import Path

# COLMAP's kMaxNumImages: pair_id = id1 * MAX_IMAGES + id2 with id1 < id2.
MAX_IMAGES = 2_147_483_647


def pair_id(a: int, b: int) -> int:
    return min(a, b) * MAX_IMAGES + max(a, b)


def sequential_pairs(names: dict[int, str], overlap: int) -> set[int]:
    order = sorted(names, key=lambda image_id: names[image_id].encode())
    return {
        pair_id(order[i], order[i + (1 << k)])
        for i in range(len(order))
        for k in range(overlap)
        if i + (1 << k) < len(order)
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--overlap", type=int, default=10)
    parser.add_argument("--keep-pairs", type=Path)
    args = parser.parse_args()
    if args.destination.exists():
        print(f"{args.destination} exists")
        return 1

    source = sqlite3.connect(f"file:{args.source}?mode=ro", uri=True)
    copy = sqlite3.connect(args.destination)
    source.backup(copy)
    source.close()

    names: dict[int, str] = dict(copy.execute("SELECT image_id, name FROM images"))
    keep = sequential_pairs(names, args.overlap)
    sequential = len(keep)
    if args.keep_pairs:
        keep |= {int(line) for line in args.keep_pairs.read_text().split()}
    copy.execute("CREATE TEMP TABLE keep (pair_id INTEGER PRIMARY KEY)")
    copy.executemany("INSERT INTO keep VALUES (?)", ((p,) for p in keep))
    before = copy.execute("SELECT COUNT(*) FROM matches").fetchone()[0]
    copy.execute("DELETE FROM matches WHERE pair_id NOT IN (SELECT pair_id FROM keep)")
    copy.execute("DELETE FROM two_view_geometries")
    copy.commit()
    after = copy.execute("SELECT COUNT(*) FROM matches").fetchone()[0]
    copy.execute("VACUUM")
    copy.close()
    print(f"{len(names)} images, {sequential} sequential pairs, {len(keep)} pairs kept in all; "
          f"kept the raw matches of {after} of {before} pairs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
