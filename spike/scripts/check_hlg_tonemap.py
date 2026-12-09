# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow"]
# ///
"""Checks a frame converted from an HLG video against an independent HLG -> SDR reference.

The reference implements the conversion specified in StudioCore's `HLGToSDR`, after ITU-R
BT.2100 and Report BT.2408-9: HLG inverse OETF and OOTF (system gamma 1.2, 1000 nit display),
display light relative to HDR reference white (203 nit), BT.2020 -> BT.709 primaries in linear
light, OOTF adjustment 1/1.15 on luminance, reference white at 90% SDR with an exponential
highlight shoulder applied as a luminance gain, BT.1886 (gamma 2.4) encoding. The HLG signal
comes from ffmpeg's decoder, not AVFoundation. The negative control writes the HLG signal as
if it were sRGB, i.e. no conversion.

Usage: check_hlg_tonemap.py VIDEO FRAME_JPEG TIME_SECONDS
"""

import json
import subprocess
import sys
from pathlib import Path

import numpy as np
from PIL import Image

HLG_A, HLG_B, HLG_C = 0.17883277, 0.28466892, 0.55991073
BT2020_TO_BT709 = np.array([
    [1.6605, -0.5876, -0.0728],
    [-0.1246, 1.1329, -0.0083],
    [-0.0182, -0.1006, 1.1187],
])
BT2020_LUMA = np.array([0.2627, 0.6780, 0.0593])
BT709_LUMA = np.array([0.2126, 0.7152, 0.0722])
PEAK_NITS, REFERENCE_WHITE_NITS, SYSTEM_GAMMA = 1000.0, 203.0, 1.2
OOTF_ADJUSTMENT, REFERENCE_WHITE_SIGNAL, SDR_GAMMA = 1.15, 0.9, 2.4
MAX_MEAN_ERROR = 3.0  # 8-bit units
MIN_CONTROL_RATIO = 2.0


def source_frame(video: Path, time: float, size: tuple[int, int]) -> np.ndarray:
    """The HLG R'G'B' signal (BT.2020 matrix, full range) of the frame shown at `time`, in [0, 1]."""
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-read_intervals", f"{max(0, time - 0.2)}%{time + 0.2}",
         "-show_entries", "frame=pts_time", "-of", "csv=p=0", str(video)],
        check=True, capture_output=True, text=True).stdout.split()
    shown = max(t for t in map(float, probe) if t <= time + 1e-6)
    width, height = size
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-ss", f"{shown - 0.001:.6f}", "-i", str(video), "-frames:v", "1", "-vf",
         f"scale=w={width}:h={height}:in_color_matrix=bt2020:in_range=tv:out_range=pc:flags=lanczos,format=rgb48le",
         "-f", "rawvideo", "-"],
        check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype="<u2").reshape(height, width, 3).astype(np.float64) / 65535


def reference_sdr(signal: np.ndarray) -> np.ndarray:
    """HLG R'G'B' (BT.2020, [..., 3]) to BT.1886-encoded BT.709 SDR in [0, 1]."""
    e = np.clip(signal, 0, 1)
    scene = np.where(e <= 0.5, e**2 / 3, (np.exp((e - HLG_C) / HLG_A) + HLG_B) / 12)
    scene_luma = scene @ BT2020_LUMA
    display = (PEAK_NITS / REFERENCE_WHITE_NITS) * scene_luma[..., None] ** (SYSTEM_GAMMA - 1) * scene
    display = np.maximum(display @ BT2020_TO_BT709.T, 0)
    luma = display @ BT709_LUMA
    x = luma ** (1 / OOTF_ADJUSTMENT)
    white = REFERENCE_WHITE_SIGNAL**SDR_GAMMA
    with np.errstate(over="ignore"):
        shoulder = 1 - (1 - white) * np.exp(-(x - 1) * white / (1 - white))
    mapped = np.where(x < 1, white * x, shoulder)
    gain = mapped / np.maximum(luma, 1e-30)
    return np.clip(display * gain[..., None], 0, 1) ** (1 / SDR_GAMMA)


def main() -> None:
    video, frame_path, time = Path(sys.argv[1]), Path(sys.argv[2]), float(sys.argv[3])
    ours = np.asarray(Image.open(frame_path).convert("RGB"), dtype=np.float64)
    signal = source_frame(video, time, (ours.shape[1], ours.shape[0]))
    reference = reference_sdr(signal) * 255
    ours_error = float(np.abs(ours - reference).mean())
    control_error = float(np.abs(signal * 255 - reference).mean())
    passed = ours_error <= MAX_MEAN_ERROR and control_error >= MIN_CONTROL_RATIO * ours_error
    print(json.dumps({
        "ours_mean_abs_error": round(ours_error, 2),
        "control_mean_abs_error": round(control_error, 2),
        "ours_mean_rgb": ours.reshape(-1, 3).mean(0).round(1).tolist(),
        "reference_mean_rgb": reference.reshape(-1, 3).mean(0).round(1).tolist(),
        "control_mean_rgb": (signal * 255).reshape(-1, 3).mean(0).round(1).tolist(),
        "passed": passed,
    }, indent=2))
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
