#!/usr/bin/env bash
# Sparse reconstruction with COLMAP (CPU build).
# Usage: run_sfm.sh <scene_dir>
#   input:  <scene_dir>/images
#   output: <scene_dir>/colmap/{database.db,sparse/N}
set -euo pipefail

scene="${1:?usage: run_sfm.sh <scene_dir>}"
images="$scene/images"
db="$scene/colmap/database.db"
sparse="$scene/colmap/sparse"

[[ -d "$images" ]] || { echo "missing $images" >&2; exit 1; }
[[ -e "$db" ]] && { echo "$db already exists, remove $scene/colmap to rerun" >&2; exit 1; }
mkdir -p "$sparse"

step() { echo "== $1 $(date +%T)"; }

step feature_extractor
colmap feature_extractor \
  --database_path "$db" --image_path "$images" \
  --ImageReader.single_camera 1 --ImageReader.camera_model OPENCV \
  --FeatureExtraction.use_gpu 0

step exhaustive_matcher
# The faiss-based CPU matcher aborts with Homebrew's COLMAP 4.2.1 + faiss 1.16.1
# (FaissException in ArrayInvertedLists::is_empty); plain brute force avoids faiss.
colmap exhaustive_matcher --database_path "$db" --FeatureMatching.use_gpu 0 \
  --SiftMatching.cpu_brute_force_matcher 1

step mapper
colmap mapper --database_path "$db" --image_path "$images" --output_path "$sparse"

step done
for model in "$sparse"/*/; do
  echo "== model $model"
  colmap model_analyzer --path "$model" 2>&1 | grep -E 'Cameras|Images|Registered|Points|Observations|reprojection'
done
