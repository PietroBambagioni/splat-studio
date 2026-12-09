#!/usr/bin/env bash
# Train msplat and Brush on the same COLMAP dataset with the same held-out views (every 8th
# image in filename order) and score both with scripts/eval_renders.py.
#
# Usage, from spike/:  scripts/bench_trainers.sh <dataset_dir> <runs_dir> [msplat_runs] [brush_seeds...]
# Example:             scripts/bench_trainers.sh data/tandt/truck runs/truck 3 42 7
#
# Each run goes to <runs_dir>/<trainer>_<n>/ with train.log (including `time -l` output) and
# eval.json. A heartbeat file records the time every 30 s, so gaps reveal system sleep.
set -euo pipefail

dataset=${1:?dataset directory}
runs=${2:?runs directory}
msplat_runs=${3:-3}
shift $(( $# < 3 ? $# : 3 ))
brush_seeds=("${@:-42}")

brush=tools/brush-v0.3.0/brush-app-aarch64-apple-darwin/brush_app
python=.venv/bin/python
steps=${STEPS:-30000}  # override for smoke tests; msplat reaches full resolution at 6000

[[ -d $dataset/images && -d $dataset/sparse/0 ]] || { echo "$dataset needs images/ and sparse/0" >&2; exit 1; }
[[ -e $runs ]] && { echo "$runs already exists" >&2; exit 1; }
mkdir -p "$runs"

( while true; do date '+%Y-%m-%d %H:%M:%S'; sleep 30; done ) > "$runs/heartbeat.log" &
heartbeat=$!
trap 'kill $heartbeat 2>/dev/null' EXIT

score() {  # <run_dir> <renders_dir>
    uv run --quiet scripts/eval_renders.py "$dataset/images" "$2" > "$1/eval.json"
    echo "$(basename "$1"): $(cat "$1/eval.json")"
}

for i in $(seq 1 "$msplat_runs"); do
    out=$runs/msplat_$i
    /usr/bin/time -l "$python" scripts/train_msplat.py "$dataset" "$out" --iterations "$steps" --renders \
        > "$runs/msplat_$i.log" 2>&1
    mv "$runs/msplat_$i.log" "$out/train.log"
    score "$out" "$out/renders"
done

for seed in "${brush_seeds[@]}"; do
    out=$runs/brush_$seed
    mkdir "$out"
    /usr/bin/time -l "$brush" "$dataset" --total-steps "$steps" --seed "$seed" \
        --eval-split-every 8 --eval-every "$steps" --eval-save-to-disk \
        --export-every "$steps" --export-path "$out" > "$out/train.log" 2>&1
    score "$out" "$out/eval_$steps"
done
