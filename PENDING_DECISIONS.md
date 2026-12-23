# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-23: Which trainer the app uses from here on
**Why now:** with the Brush the app ships, a long video trains in 23 to 45 minutes. Two experiments of today take 1 to 4 minutes for a better score. Both change a tool of the product, and the second one also a decision of `PLAN.md` ("a custom trainer is excluded").
**Measured** on this Mac, every 8th photo held out: PSNR, SSIM, time from the launch to the last PLY. In brackets the PSNR with the best factor per channel for each photo, the fair one when a trainer corrects the exposure:

| | Brush as shipped, 30,000 steps | changed Brush | trainer of our own, not final |
|---|---|---|---|
| IMG_2065, 985 photos | 25.51 (25.73), 0.904, 23-32 min | 26.1 (26.3), 0.904, 1.9 min; 26.94 (27.15), 0.914, 4.4 min | 26.5 (26.8), 0.906, 2.9 min; 26.93 (27.27), 0.913, 4.4 min |
| IMG_2006, 225 photos | 36.90, 0.969, 17.7 min | 36.6 (37.3), 0.970, 1.6 min; 37.28 (37.74), 0.971, 3.2 min | 37.52 (37.85), 2.2 min |
| truck, 251 photos | 26.18, 0.897, 25-29 min | 25.78, 0.900, 4.3 min; 26.08, 0.902, 8.0 min | 26.41, 1.6 min |
| Peak memory on IMG_2065 | 9.6 GB | 11.6 GB; 15.1 GB | 13.4 GB in the first run |

**Options**
1. *Keep Brush as it is.* Nothing to maintain.
2. *The changed Brush* (`spike/brush`, branch `exp/m3-fast-training`). The app stays as it is: same command line, log, snapshots and PLY. To do: ship its binary, add an optional field to `Brush.Parameters` (and so to `run.json`) for the recipe, and a picker to the Training view; old runs keep their meaning. Cost: a patch of 4,000 lines on a pinned commit, to redo if we ever want a newer Brush.
3. *The trainer of our own* (`spike/instantgs-metal`, branch `exp/instantgs-metal`: the recipe of InstantGS in 2,400 lines of Swift and Metal). Faster for the same score on two scenes and as fast on the longest, no Rust, and it could draw its preview from memory instead of from PLY files. Cost: it is a command line program without progress, cancelling or snapshots; places that few photos see come out worse, and different at every run (the first photo of IMG_2006 between 19.6 and 28.5 dB, against 29.0 and 31.5 in two runs of the changed Brush); a trainer to maintain. Its session is still working on it.

**Recommendation:** 3 as the trainer to end up with, and 2 in the meantime. The third has the better trade between time and score, but what the app needs around it is still to be written. The second is ready, makes long videos 12 times faster at a better score, and is as easy to take out as to put in; without hurry it can be skipped. Before either replaces today's Brush, look at a model of each in the editor: held-out photos are all near the path of the camera, so these numbers say little about what is seen from elsewhere.
