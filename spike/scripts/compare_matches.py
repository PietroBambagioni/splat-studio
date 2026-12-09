"""Compare the raw matches of two COLMAP databases built from the same images.

Pairs are keyed by image names, not ids: feature extraction is multi-threaded, so two
extractions of the same images assign image ids in different orders. Feature indices are
comparable as long as both databases were extracted with the same SIFT settings.
A pair missing from one database counts as a pair with zero matches.

Run from the spike/ uv project:
    uv run scripts/compare_matches.py <ours.db> <reference.db>
"""

import argparse
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

import numpy as np

MAX_NUM_IMAGES = 2147483647  # COLMAP pair_id = image_id1 * MAX_NUM_IMAGES + image_id2, id1 < id2

PairMatches = dict[tuple[str, str], np.ndarray]  # (name1, name2), name1 < name2 -> sorted match codes


def read_matches(database: Path) -> PairMatches:
    uri = f"{database.resolve().as_uri()}?mode=ro"
    pairs: PairMatches = {}
    with closing(sqlite3.connect(uri, uri=True)) as conn:
        names = dict(conn.execute("SELECT image_id, name FROM images"))
        for pair_id, n, cols, blob in conn.execute("SELECT pair_id, rows, cols, data FROM matches WHERE rows > 0"):
            id2 = pair_id % MAX_NUM_IMAGES
            id1 = (pair_id - id2) // MAX_NUM_IMAGES
            data = np.frombuffer(blob, dtype=np.uint32).reshape(n, cols).astype(np.int64)
            name1, name2 = names[id1], names[id2]
            if name1 > name2:
                name1, name2 = name2, name1
                data = data[:, ::-1]
            pairs[(name1, name2)] = np.sort(data[:, 0] << 32 | data[:, 1])
    return pairs


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ours", type=Path)
    parser.add_argument("reference", type=Path)
    args = parser.parse_args()

    ours = read_matches(args.ours)
    reference = read_matches(args.reference)
    empty = np.empty(0, dtype=np.int64)

    keys = ours.keys() | reference.keys()
    ref_total = ours_total = common = identical = 0
    for key in keys:
        mine, ref = ours.get(key, empty), reference.get(key, empty)
        ref_total += ref.size
        ours_total += mine.size
        common += np.intersect1d(ref, mine, assume_unique=True).size
        identical += int(np.array_equal(ref, mine))

    print(f"pairs with matches: {len(keys)}  identical: {identical} ({identical / max(len(keys), 1):.2%})")
    print(f"matches  reference: {ref_total}  ours: {ours_total}  common: {common}")
    print(f"recall (reference reproduced): {common / max(ref_total, 1):.4%}")
    print(f"precision (ours also in reference): {common / max(ours_total, 1):.4%}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
