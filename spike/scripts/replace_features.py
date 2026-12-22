"""Fills a COLMAP database made by `feature_importer` with the features, and matches, of another one.

The S2 check of METAL_PORT.md: `feature_importer` with an empty feature file per image ("0 128")
makes COLMAP's camera, rig, frame and image rows and empty features; this script replaces those as
StudioCore would after extracting SIFT itself. Images are paired by name, since ids differ between
the two databases, so each match goes under its new pair id with its columns swapped when the order
of the ids changes. The source is only read.

    uv run python scripts/replace_features.py <imported.db> <source.db>
"""

import argparse
import sqlite3
from contextlib import closing
from pathlib import Path

import numpy as np

# COLMAP's kMaxNumImages: pair_id = id1 * MAX_IMAGES + id2 with id1 < id2.
MAX_IMAGES = 2_147_483_647


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("imported", type=Path)
    parser.add_argument("source", type=Path)
    args = parser.parse_args()
    source_uri = f"{args.source.resolve().as_uri()}?mode=ro"
    with closing(sqlite3.connect(args.imported)) as target, closing(sqlite3.connect(source_uri, uri=True)) as source:
        by_name = dict(target.execute("SELECT name, image_id FROM images"))
        names = dict(source.execute("SELECT image_id, name FROM images"))
        if by_name.keys() != set(names.values()):
            raise SystemExit("the databases hold different images")
        new_id = {old: by_name[name] for old, name in names.items()}
        with target:
            for table, columns in (("keypoints", "rows, cols, data"), ("descriptors", "type, rows, cols, data")):
                assignments = ", ".join(f"{column} = ?" for column in columns.split(", "))
                for image_id, *values in source.execute(f"SELECT image_id, {columns} FROM {table}"):
                    target.execute(f"UPDATE {table} SET {assignments} WHERE image_id = ?", (*values, new_id[image_id]))
            for pair_id, rows, cols, data in source.execute("SELECT pair_id, rows, cols, data FROM matches"):
                a, b = new_id[pair_id // MAX_IMAGES], new_id[pair_id % MAX_IMAGES]
                if a > b and data:
                    data = np.frombuffer(data, np.uint32).reshape(rows, cols)[:, ::-1].tobytes()
                target.execute(
                    "INSERT INTO matches (pair_id, rows, cols, data) VALUES (?, ?, ?, ?)",
                    (min(a, b) * MAX_IMAGES + max(a, b), rows, cols, data))
        print(*(f"{table}: {target.execute(f'SELECT count(*), sum(rows) FROM {table}').fetchone()}"
                for table in ("keypoints", "descriptors", "matches")), sep="\n")


if __name__ == "__main__":
    main()
