# A faster Brush

Brush `d43bd1e` with changes that make a training step cheaper and options that need fewer
steps. The app ships it next to our own trainer (`Trainer/`). Without the options it reaches the scores of upstream, within the spread between runs. The measurements, what was
tried and discarded, and the sources are in `DECISIONS.md`, 2026-12-23.

| File | |
|---|---|
| `brush.patch` | the changes to Brush |
| `cubecl-metal.patch` | the changes to its Metal runtime: uploads and small reads no longer wait for the GPU |
| `fetch.sh` | downloads Brush and its dependencies into `spike/tools/brush-main-d43bd1e`, the offline copy: once, in a new clone |
| `build.sh` | applies both patches to the offline copy and builds `spike/tools/brush-d43bd1e-fast/brush-cli` |
| `train.py` | trains a dataset with one of the recipes and scores it on held-out photos |

```bash
spike/brush/fetch.sh          # new clone only; needs Rust and the network
spike/brush/build.sh          # from the repository; needs Rust, no network
cd spike
uv run brush/train.py data/iphone_2006/dataset runs/2006_standard
uv run brush/train.py data/tandt/truck runs/truck_long --recipe long --no-exposures --no-fill
```

## What a step no longer does

- **Update splats the view does not show.** Adam moves a splat for many steps after its last gradient. The steps a splat
  missed are now taken all at once when a view needs it again, in closed form (`deferred_adam.rs`).
- **Blur the images again in the backward pass of the loss** (`brush-loss`).
- **Work pixel by pixel in the rasterizers.** A thread takes 2x2 pixels, and the backward pass replays the splats of a tile
  from the front.
- **Wait for the CPU in the middle.** Buffers have the size the view took at its last visit (`view_sizes.rs`).
- **Test every splat against the view.** They are kept in Morton order and tested 256 at a time first (`runs.rs`).
- **Stop for a checkpoint.** Another thread writes it.

## New options of `brush-cli`

| Option | |
|---|---|
| `--coarse-until-iter`, `--sample-until-iter`, `--step-pixels` | train on reduced images first, then on some pixels of the full-size ones |
| `--lr-factors`, `--average-from-iter` | large learning rates to the end, and the mean of the last steps to take their noise away |
| `--fill-gaps` | first splats also between the SfM points, where a view has none |
| `--match-exposures` | the exposure of each photo, from the colors of the SfM points |

`train.py` sets them. With `--match-exposures` held-out photos are scored at their own exposure, which comes from their own
pixels: compare the PSNR with the best factor, for both.
