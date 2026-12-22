"""Makes the SIFT fixture of StudioCoreTests: a synthetic texture and COLMAP's features of it.

The texture is fractal noise with ellipses and rectangles of many sizes on it, so it has features on
every octave, keypoints with two orientations and strong edges. It is a color JPEG with 4:2:0 chroma,
like the frames, so the comparison covers the decoder and the grey conversion too. COLMAP extracts it
on the CPU with its defaults, and once more reduced to 160 px, as it reduces images above 3200 px.

    uv run python scripts/make_sift_fixture.py ../StudioCore/Tests/StudioCoreTests/Fixtures/sift
"""

import argparse
import shutil
import sqlite3
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw
from scipy.ndimage import gaussian_filter

WIDTH, HEIGHT = 241, 180  # An odd width: halving it drops a column.


def texture(seed: int) -> Image.Image:
    rng = np.random.default_rng(seed)
    # One noise for the brightness and a weaker one per channel for the color.
    noise = sum(
        2.0**octave * gaussian_filter(rng.standard_normal((HEIGHT, WIDTH, 4)), (2.0**octave, 2.0**octave, 0), mode="wrap")
        for octave in range(5)
    )
    noise = noise[..., :1] + 0.4 * noise[..., 1:]
    base = Image.fromarray(np.uint8(np.clip(128 + 22 * noise / noise.std(), 0, 255)))
    # Shapes are drawn at 4x and reduced, for smooth edges.
    shapes = Image.new("RGB", (4 * WIDTH, 4 * HEIGHT))
    mask = Image.new("L", shapes.size)
    for _ in range(30):
        x, y = rng.uniform(0, 4 * WIDTH), rng.uniform(0, 4 * HEIGHT)
        w, h = np.exp(rng.uniform(np.log(12), np.log(160), 2))
        box = (x - w, y - h, x + w, y + h)
        kind = "ellipse" if rng.random() < 0.5 else "rectangle"
        getattr(ImageDraw.Draw(shapes), kind)(box, fill=tuple(int(c) for c in rng.integers(20, 236, 3)))
        getattr(ImageDraw.Draw(mask), kind)(box, fill=170)
    size = (WIDTH, HEIGHT)
    return Image.composite(shapes.resize(size, Image.Resampling.BOX), base, mask.resize(size, Image.Resampling.BOX))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path)
    output: Path = parser.parse_args().output
    output.mkdir(parents=True, exist_ok=True)
    texture(seed=11).save(output / "texture.jpg", quality=95, subsampling="4:2:0")
    extract(output, "colmap.db", [])
    extract(output, "colmap-160.db", ["--FeatureExtraction.max_image_size", "160"])


def extract(output: Path, name: str, options: list[str]) -> None:
    with tempfile.TemporaryDirectory() as folder:
        shutil.copy(output / "texture.jpg", folder)
        database = Path(folder) / "colmap.db"
        subprocess.run(
            ["colmap", "feature_extractor", "--database_path", database, "--image_path", folder,
             "--ImageReader.camera_model", "SIMPLE_RADIAL", "--FeatureExtraction.use_gpu", "0", *options],
            check=True, capture_output=True)
        with sqlite3.connect(database) as connection:
            print(connection.execute("SELECT name, rows FROM images JOIN keypoints USING (image_id)").fetchall())
        connection.execute("PRAGMA journal_mode = DELETE")
        connection.execute("VACUUM")
        connection.close()
        shutil.copy(database, output / name)


if __name__ == "__main__":
    main()
