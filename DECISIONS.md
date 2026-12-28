# Decisions

Choices the code alone does not explain: alternatives discarded, parameters chosen from data,
abandoned experiments, things removed, deviations from what was agreed. Decisions settled before
2026-12-10 are in `PLAN.md` (M0 and M1). Important decisions waiting for Pietro are in
`PENDING_DECISIONS.md` and move here once answered.

Format, newest first:

```
## YYYY-MM-DD: <title>
**Status:** decided | approved by Pietro | rejected by Pietro | superseded by <title>
**Context:** what had to be chosen and why now.
**Decision:** what was chosen.
**Alternatives:** what else was considered and why it lost.
**Sources:** links or measurements behind the choice.
```

## 2026-12-28: The code is on GitHub, public; captures and trainings have no copy
**Status:** decided by Pietro
**Context:** the repository had no remote, and Time Machine has no disk on this Mac.
**Decision:** `main` is on GitHub in a public repository, which stays public. Captures, test projects and trainings exist only on this Mac and can be lost.
**Alternatives:** a private repository; Time Machine on an external disk; an encrypted copy of the frames and datasets, 3.5 GB, in iCloud Drive. The frames and datasets of IMG_2006 and IMG_2065 cannot be made again, as their videos are gone from the project.

## 2026-12-28: Closing the window does not quit the app, and quitting asks first
**Status:** decided, after an audit Pietro asked to act on
**Context:** quitting or opening another project dropped the editor's unsaved edits without a word, and quitting during a training left Brush running to the end.
**Decision:** `applicationShouldTerminate` asks when a job runs or edits are unsaved, cancels the job and quits once its tool has stopped. Opening another project asks about the edits too. Closing the window no longer quits: the project, its job and the editor stay, and the Dock icon opens the window again.
**Alternatives:** asking when the window closes, and quitting with it as before. macOS asks the app only after the window is gone, and "Cancel" was followed at once by another request to quit. SwiftUI owns the window's delegate, so asking earlier takes a stand-in for it.
**Checked** in a copy of the app driven by a script, with a synthetic PLY of 5,000 splats and a Brush training: quit, close and open again, switch project, each with both answers. After "Stop and Quit" no `brush-cli` is left and the run is `cancelled`. Not clicked by hand.
**Sources:** [`applicationShouldTerminate`](https://developer.apple.com/documentation/appkit/nsapplicationdelegate/applicationshouldterminate(_:)), [Graceful Application Termination](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/AppArchitecture/Tasks/GracefulAppTermination.html). [A thread](https://forums.swift.org/t/task-not-firing-in-a-notification-closure/81170) suspects that main-actor tasks do not run after `.terminateLater`: they do here.

## 2026-12-28: What the audit changed in the pipeline and in training
**Status:** decided, after an audit Pietro asked to act on
**Decision:**
- **Manual choices end with the set of videos.** Videos share the target count, so after importing another one `a_00003.jpg` went from 0.5 s to 1.0 s and stayed discarded. `BlurStep.overrides(_:madeOn:survivingWith:)` drops the choices on video frames when the videos change, and keeps those on photos, whose names do not depend on the rest. Not caught: a video removed and another imported under the same name.
- **A video gives the candidates asked for** (`FramesStep` version 4). It gave one more, which competed with the first ones of the next video. Every project extracts its frames again at the next Run: those whose video is gone or a file of zeros (the IMG_2065 ones) must not be run, as the failed step drops the records of the steps after it.
- **A damaged video fails.** AVAssetReader ends at a damaged stretch with status `completed` and no error: 11 frames of 20 passed for the whole video. The step compares the last frame with the end of the track or with the last sample, whichever comes first. Videos trimmed without encoding, with longer audio, with a still end or with B-frames pass, and so does IMG_2007.
- **Imports are copied and hashed outside `source/`.** A crash left there a file without its record: extracted all the same, and refused when imported again.
- **While a trainer runs, the last two exports stay**, and a run that fails loses an export that was half written: Brush writes in place, and pruning could leave only that one.
- **A quality always trains at SH degree 3**, as its recipe was measured. The degree of an earlier run by steps stayed in the settings, hidden.
- Importing goes on after a refused file, and lists the refused ones. Cancel stops the blur step at once.

**Removed:** `spike/webview-host`, `run_sfm.sh`, `select_sharp.py`, `compare_matches.py` and `make_test_ply.py`, replaced by `StudioEditor`, `SfMStep`, `BlurStep` and `RealGPUMatcherCheck`, or not used by anything.

## 2026-12-28: A new clone can build the app
**Status:** decided, after an audit Pietro asked to act on
**Context:** `spike/tools/`, which git ignores, held the only copy of what Brush and SuperSplat are built from.
**Decision:** `spike/brush/fetch.sh` downloads Brush d43bd1e and vendors its dependencies; `tools/supersplat/install.sh` downloads and builds SuperSplat v3.10.2. Both name the full commit.
**Checked** in an empty folder: Brush's source and its 1,044 dependencies, and SuperSplat's `dist`, are identical to those on this Mac. Brush builds from them. Its hash differs from the app's, as the program contains the paths of its sources.
**Alternatives:** the sources in git, as for COLMAP: 1 GB for Brush.

## 2026-12-23: Runs can be archived: a compressed PLY in an Apple Archive
**Status:** decided by Pietro
**Context:** a trained PLY takes 248 bytes a splat, 430-730 MB a scene.
**Decision:** "Archive…" on a run, after a confirmation, puts its files and its last snapshot, as a compressed PLY, into `runs/<id>/<id>.aar`, reads the archive back, and deletes the snapshots; if anything fails they stay. "Restore" writes the PLY again and deletes the archive. `run.json` does not change: a run is archived when its folder has the archive and no snapshot. Until it is restored it has no preview and does not open in the Editor.
- The compressed PLY is the one of PlayCanvas, written and read by our own code (`CompressedPLY`): macOS opens the archive with a double click, and SuperSplat the file inside. A file written by the library of SuperSplat is among the fixtures.
- An opaque splat comes back with a logit of 6.9, where that library writes infinity.

**Measured** on the InstantGS High models of IMG_2006 (1.74 M splats) and IMG_2065 (2.94 M): each format written by the `splat-transform` 3.13.1 that comes with SuperSplat, turned back into a PLY, drawn by Brush on the held-out photos.

| | IMG_2006 | PSNR | IMG_2065 | PSNR | Loses |
|---|---|---|---|---|---|
| PLY | 432 MB | 37.79 | 728 MB | 27.00 | - |
| PLY, bytes separated, xz | 310 MB | 37.79 | | | nothing |
| compressed PLY | 107 MB | 37.64 | 180 MB | 26.96 | 0.04-0.15 dB |
| **compressed PLY in an LZFSE archive** | **56 MB** | 37.64 | **114 MB** | 26.96 | 0.04-0.15 dB |
| SPZ 4 | 38 MB | 34.41 | 80 MB | | 3.4 dB |
| SOG 3, color error 2 | 32 MB | 37.26 | | | 0.5 dB |
| SOG 3 | 26 MB | 36.93 | 49 MB | 26.41 | 0.6-0.9 dB |

**In the app**, on runs it had trained, scored before and after archiving and restoring:

| | PLY | Archive | Archived in | PSNR |
|---|---|---|---|---|
| IMG_2006, InstantGS High | 439 MB | 57 MB | 0.9 s | 37.86 -> 37.73 |
| IMG_2065, InstantGS High | 728 MB | 114 MB | 1.7 s | 27.01 -> 26.98 |
| IMG_2006, Brush Fast | 201 MB | 29 MB | 0.4 s | 27.28 -> 27.27 (*) |

(*) Low because this drawing does not follow the exposure of each photo, as the score in the app does: Brush by quality trains with `--match-exposures`, and its PLY has one exposure for the whole scene.
**Alternatives:** SOG, twice as small again, but it loses 0.6-0.9 dB and needs Node; it is for the web, and SuperSplat exports it from the Editor tab. SPZ loses 3.4 dB, because it rounds the harmonics to 4-5 bits. Without any loss a PLY shrinks by 1.4 times only. Archiving a whole project, without `frames/`, `colmap/` and `dataset/`: they come back only from the source video, and the `source/` of today's IMG_2065 projects has none, only a file of zeros of the right size, or nothing.
**Sources:** [PlayCanvas on splat formats](https://developer.playcanvas.com/user-manual/gaussian-splatting/formats/), [on its compressed PLY](https://blog.playcanvas.com/compressing-gaussian-splats/), [SOG](https://developer.playcanvas.com/user-manual/gaussian-splatting/formats/sog/), [SPZ](https://raw.githubusercontent.com/nianticlabs/spz/main/README.md).

## 2026-12-23: Experiments and build products of the new trainers deleted
**Status:** asked by Pietro (the project folder took 106 GB)
**Decision:** deleted from the worktree of the InstantGS experiment its training runs (30 GB; their scores are in the entries of today), except the best model of each scene: `2065_v_x5`, `2006_eb_x3`, `truck_v_x3` in `spike/runs/instantgs`. Deleted the builds of that worktree and the source tree that `spike/brush/build.sh` leaves next to `brush-cli` (4.5 GB each time): the app needs only the program. The disk gained 55 GB.
- Also, chosen by Pietro from a list: the worktrees `fast-training` and `metal-matching`, whose branches are in `main` and stay; the snapshots before the last in every run of `exp_2065_1000x4_exh`, `check_old_poses_2065` and `check_own_colmap_2065`; the project `check_metal_2065`. The folder went from 106 to 41 GB.
- The six runs of the projects in `video/` are archived (4.1 GB -> 0.5), their original PLYs deleted: Pietro asked for it. Each archive was read back with `aa` and with the library of SuperSplat, and has as many splats as before. "Restore" brings them back.

## 2026-12-23: Two trainers in the app, ours and the changed Brush, with a quality instead of steps
**Status:** decided by Pietro (option A of the proposal), after looking at two models of our trainer in SuperSplat
**Context:** our trainer is ready (entry of the same day on InstantGS), and the entry below says that both new trainers go in together.
**Decision:**
- The Training view has a trainer, InstantGS (ours, the default of a new project) or Brush, and a quality. The steps follow from the number of photos: InstantGS takes its 1,600 steps once for Fast (twice above 400 photos) and three times for High (five times above 500); Brush 13,000 or 26,000, the `standard` and `long` recipes of `spike/brush/train.py`. The thresholds rest on three scenes.
- Brush by a number of steps stays, with SH degree and refine interval: it is what the runs of today are, and the changed Brush gives them the same scores within the spread between runs. A project with runs still starts from the settings of its newest one.
- `run.json` has two optional fields more, `trainer` and `quality`. Without them a run is a Brush run by steps.
- Ours is a program, `igs`, that the app runs as it runs Brush: cancelling is SIGTERM, its 10-13 GB go back to the system when it ends, and a crash does not take the app with it. The kernels are inside it, so its hash in `run.json` identifies them too. Building the app builds it.
- It moved from `spike/instantgs-metal` to `Trainer/`, with the notices of InstantGS and msplat (Apache-2.0). `spike/brush` builds the changed Brush into `spike/tools/brush-d43bd1e-fast/`, where the app takes it.
- The build phase that compiles `igs` needs `ENABLE_USER_SCRIPT_SANDBOXING = NO`: SwiftPM starts a sandbox of its own, and macOS does not allow one inside another.

**Checked** in the running app, on battery (so the times are upper bounds), every 8th photo held out:

| | From the app | Prototype |
|---|---|---|
| IMG_2065, InstantGS High | 26.98 dB, 4 min 48 s | 27.00 dB |
| IMG_2006, InstantGS High | 37.82 dB, 2 min 48 s | 37.69 dB (3 seeds) |
| IMG_2006, Brush Fast | 36.82 dB, 1 min 36 s | 36.4-36.75 dB |

Cancel stops `igs` in 0.2 s, and `igs` also stops when the app that started it is gone, because its terminal closes; Brush goes on to the end, as before. The result opens in the Editor tab. The live preview keeps up in an optimized build, where a snapshot of 2.9 M splats loads in 2.1 s. In a debug build SplatIO is much slower and the preview falls behind: when IMG_2065 ended, at step 7,999, it still showed step 5,600. Use Release to watch a long video. No drone video has been trained on yet.
**Alternatives:** ours with the Brush of before, as recommended to Pietro: no patches of 8,200 lines to carry along, for nearly the same results. Ours as a library in the app: it would save the parsing of its lines, and take the app down with it.

## 2026-12-23: The app keeps its Brush until our own trainer is ready, then both new trainers go in together
**Status:** decided by Pietro
**Context:** with the Brush the app ships, a long video trains in 23 to 45 minutes. Two experiments of today take 1 to 4 minutes for a better score: the changed Brush of the next entry, ready for the app, and a trainer of our own (`exp/instantgs-metal`: the recipe of InstantGS in Swift and Metal), which still lacks what the app needs around it. The proposal was to ship the first while waiting for the second.
**Decision:** no change to the app now, not even the changed Brush. When the trainer of our own is ready, everything goes in at once. `PLAN.md` still excludes a custom trainer: that line changes with it.
**Measured** on this Mac, every 8th photo held out: PSNR, SSIM, time from the launch to the last PLY. In brackets the PSNR with the best factor per channel for each photo, the fair one when a trainer corrects the exposure:

| | Brush as shipped, 30,000 steps | changed Brush | trainer of our own, not final |
|---|---|---|---|
| IMG_2065, 985 photos | 25.51 (25.73), 0.904, 23-32 min | 26.1 (26.3), 0.904, 1.9 min; 26.94 (27.15), 0.914, 4.4 min | 26.5 (26.8), 0.906, 2.9 min; 26.93 (27.27), 0.913, 4.4 min |
| IMG_2006, 225 photos | 36.90, 0.969, 17.7 min | 36.6 (37.3), 0.970, 1.6 min; 37.28 (37.74), 0.971, 3.2 min | 37.52 (37.85), 2.2 min |
| truck, 251 photos | 26.18, 0.897, 25-29 min | 25.78, 0.900, 4.3 min; 26.08, 0.902, 8.0 min | 26.41, 1.6 min |
| Peak memory on IMG_2065 | 9.6 GB | 11.6 GB; 15.1 GB | 13.4 GB in the first run |

**Still missing in the trainer of our own:** it is a command line program without progress, cancelling or snapshots, and places that few photos see come out worse, and different at every run (the first photo of IMG_2006 between 19.6 and 28.5 dB, against 29.0 and 31.5 in two runs of the changed Brush).
**To do in the app for the changed Brush:** ship its binary, add an optional field to `Brush.Parameters` (and so to `run.json`) for the recipe, and a picker to the Training view; old runs keep their meaning.
**Before they go in,** look at a model of each in the editor: held-out photos are all near the path of the camera, so these numbers say little about what is seen from elsewhere.
**Alternatives:** the changed Brush in the app right away, as proposed: faster trainings sooner, but two changes to the Training view and to `run.json` instead of one.

## 2026-12-23: Where Brush spends a training step, and a changed Brush that trains long videos in minutes
**Status:** measured on `exp/m3-fast-training`; it goes into the app together with our own trainer, see the entry above
**Context:** Pietro asked for a training 1000× faster. On this Mac that is out of reach: 45 minutes would become 2.7 seconds, as long as it takes to decode the 985 photos of IMG_2065 once, and InstantGS, the fastest published method, needs 2 seconds for truck on an RTX 5090. The question became how much of a step, and how many steps, are needed for the quality of upstream's 30,000.
**Where the time went.** GPU time by kernel, IMG_2065 at 1064×1892, 50 steps from a trained model of 2.13M splats: 56 ms, of which about 25 to update the 93% of the splats the view did not show (dense Adam, refine statistics), 12 in the backward rasterizer, 8 in the backward of the loss, 3.5 in the forward rasterizer. For about 7 ms more per step the GPU waited for the CPU.
**Decision:** a patch to Brush `d43bd1e` in `spike/brush`, and recipes for short trainings on top of it (`train.py`). Its README says what a step no longer does and what the new options are. A full-size step from trained models, on a quiet machine: 59.6 → 19.0 ms with 2.13M splats, 106.3 → 32.4 ms with 4.52M.
**Measured**, every 8th photo held out. The seconds go from the launch to the end without the scoring; in brackets the PSNR with the best factor per channel for each photo, the fair one when a trainer corrects the exposure:

| | steps | PSNR | SSIM | splats | time |
|---|---|---|---|---|---|
| IMG_2065, upstream, refine 1000 | 30,000 | 25.51 (25.73) | 0.904 | 2.13M | 23-32 min |
| changed Brush with upstream's arguments | 30,000 | 25.41 (25.71) | 0.903 | 2.15M | 465 s |
| short | 8,000 | 25.36 (25.61) | 0.895 | 1.50M | 66 s |
| standard, 4 runs with seed 42 and 1 with 43 | 13,000 | 26.07-26.13 (26.31-26.35) | 0.904 | 2.00M | 110-116 s |
| standard without exposures | 13,000 | 25.92 (26.16) | 0.904 | 2.00M | 111 s |
| long, 2 runs | 26,000 | 26.90, 26.94 (27.15) | 0.914 | 3.00M | 263 s |
| IMG_2006, upstream | 30,000 | 36.90 | 0.969 | 0.39M | 17.7 min |
| short | 8,000 | 36.02 (36.80) | 0.969 | 0.85M | 61 s |
| standard, 2 runs | 13,000 | 36.42, 36.75 (37.14, 37.38) | 0.970 | 0.85M | 95 s |
| long | 26,000 | 37.28 (37.74) | 0.971 | 0.84M | 193 s |
| truck, upstream | 30,000 | 26.18-26.20 | 0.897 | 1.59M | 25-29 min |
| changed Brush with the app's arguments | 30,000 | 26.14 | 0.898 | – | 739 s |
| standard, without exposures and filled gaps | 13,000 | 25.78 | 0.900 | 1.64M | 260 s |
| long, the same | 26,000 | 26.08 | 0.902 | 1.64M | 481 s |

On IMG_2065, LPIPS (VGG, every other held-out photo) is 0.293 for upstream, 0.295 for standard and 0.274 for long. Opaque splats where the rays to the SfM points say there is air: 1.74% of the opaque ones for upstream, 1.17% for standard. Two standard runs differ by up to 5 dB on single photos of places that few others see. Snapshots every 1,000 steps, as the app wants them, cost less than the spread between runs. Peak memory on IMG_2065 is 9.6 GB for upstream, 11.6 for standard and 15.1 for long.
**What the recipe is made of**, each measured alone, PSNR on held-out photos:
- Images of at most 0.15 and then 0.6 megapixels for the first 8 steps of 13, then one full-size pixel in four on a grid that moves at random: no loss against full-size steps after the reduced ones (25.58 against 25.55 dB on IMG_2065), 27% less time.
- Learning rates three times Brush's at the start, for positions and view-dependent colors throughout (+0.3 dB on IMG_2065). At the end they are still 1.5 times Brush's, and the result is the mean of the last 2 steps of 13: +0.13-0.15 dB on both truck and IMG_2065 over letting them decay to half.
- SSIM weight 0.5 instead of 0.2: +0.14 dB on both.
- At most 2M splats for 13,000 steps: without the limit 2.8M, slower and no better.
- First splats also between the SfM points: +0.4 dB on IMG_2065 after 3,000 steps, +0.1-0.2 at the end on both videos, -0.15 on truck, where the gaps are sky and background. Off there.
- The exposure of each photo from the colors of the SfM points (robust least squares on about 250,000 sights): +0.15-0.2 dB on IMG_2065, whose brightest photo has 5 times the exposure of the darkest. It takes 1 to 3 s.

**Discarded with data**
- *Raster tiles of 8 pixels* instead of 16: 6.7M splat-tile pairs per view against 2.1M, for 19% fewer pixel evaluations. Splats are large here, with a median radius of 18 px.
- *Depth keys of 16 bits*: 4 sorting passes instead of 7, but splats closer than 0.05% in depth are drawn in random order.
- *A second optimizer for the colors* (Kaczmarz, as in tomography): 24.29 dB where Adam with the right rates reaches 24.25.
- *A momentum that waits for the next view*: 23.90 dB against 24.48. *A lower SH degree while images are reduced*: 24.93 against 25.55.
- *A squared error in the loss*, weights 2 and 15: no better PSNR, more splats or a lower SSIM.
- *From InstantGS*, on truck at 6,000 steps: its beta1 of 0.6 and its pruning by Adam's second moment do nothing or cost 0.2 dB here. Its split along the longest axis brings 0.2 dB on truck but nothing on IMG_2065 (25.86 against 25.88 dB, and slower).
- *Pruning the trained model without retraining*: 30% fewer splats cost 0.6 dB.

**The other experiment**, `exp/instantgs-metal`, ports InstantGS to a trainer of our own: better on truck and IMG_2006 in less time, the same on IMG_2065. The comparison is in the entry above. Ablations on a copy of it, truck, 26.14 dB in 52 s as it is: with the loss of 3DGS 25.67 in 28 s, with Brush's split 25.88, without pruning 26.20, without splits on a grid 26.10. Its loss and its split are what matters. The exposures, which help here, cost it 0.3 dB on both videos.
**Checked:** Brush's own tests and 26 new ones, 175 in all on the Metal runtime of the trainer: gradients against finite differences, deferred Adam against the dense one in double precision, images against references. `RealBrushSpikeCheck` passes on truck (within 0.1 dB of M0), and IMG_2065 with upstream's arguments is within the 0.25 dB that `PLAN.md` allows between runs. Not checked: Brush's own app and its C bindings, which we do not use.
**Noticed in Brush, not touched:** in `get_tile_offsets`, if padding rows follow the last real tile, that tile's end is never written. Brush's image cache (6 GiB by default) does not hold all the photos of IMG_2065.
**Sources:** [InstantGS](https://arxiv.org/abs/2612.29510) and [its code](https://github.com/jonggul2/InstantGS); [HiGS](https://arxiv.org/abs/2611.31918) (deferred updates); [DashGaussian](https://arxiv.org/abs/2503.18402) and [TurboGS](https://arxiv.org/abs/2606.15924) (resolution schedules, sampled pixels); [EDGS](https://arxiv.org/abs/2504.13204) and [The Role of Initialization](https://arxiv.org/abs/2603.20714) (first splats); [Robust Gaussian Splatting](https://arxiv.org/abs/2404.04211), [Park et al.](https://openaccess.thecvf.com/content_cvpr_2016/html/Park_Efficient_and_Robust_CVPR_2016_paper.html) and [Moulon et al.](https://hal-enpc.archives-ouvertes.fr/hal-00873517) (exposure from tracked points); [FastGS](https://arxiv.org/abs/2511.04283); [Grendel](https://arxiv.org/abs/2406.18533) (batches of views).

## 2026-12-23: Spike: the training recipe of InstantGS on Metal, as a trainer of our own
**Status:** approved by Pietro as an experiment in `spike/`; passes its gate on truck (25.7 dB in less than 5 minutes), and on both phone videos with more steps; not in the app
**Context:** InstantGS (arXiv 2612.29510, Apache-2.0, CUDA only) reports 26.30 dB on truck with 1,600 steps and 8,600 views, where 3DGS has 25.44 with 30,000. `PLAN.md` excludes a trainer of our own from the product, and this does not change it: the spike says whether the recipe is worth more.
**Decision:** a small trainer in Swift and Metal in `spike/instantgs-metal`, with the Quality preset. Density control runs on the CPU, on the memory it shares with the GPU: 36 events in a training. The CUDA kernels make threadgroups wait for each other (tile splits, onesweep sort), which Metal does not guarantee to work: here binning is count, prefix sum, scatter and a sort per tile. Moments stay in 32 bits: the 8-bit formats of the paper save memory traffic, not steps.
**Verified:** the plan of all the steps is the one that InstantGS's own code compiles; the image is that of a simple renderer in double precision; the gradients agree with differences of the loss within 0.1%, with nothing cut at 1/256 and large splats, because InstantGS leaves the cut and the filter's opacity out of its gradients and so do we. With the cut and small splats the gradients of scale and rotation differ by more than 4%.
**Result on truck** (32 held-out photos, `eval_renders.py`, launch to export, M4 Pro): 26.32 and 26.26 dB with seeds 42 and 43, SSIM 0.900, in 60 s with 2.1M splats. That is with InstantGS's own filter (variance 0.1, and opacity taken from small splats): the same PLY has 26.30 dB in Brush's `mip` mode, which has that filter, and only 24.46 in its default mode, which has the one of 3DGS (variance 0.3).
**So `--standard` is the one to use for viewers:** it trains with the filter of 3DGS and does not cut the tails (`boxScale` 1 instead of 0.7). One run, seed 42: 26.19 dB in our renderer, 26.21 and SSIM 0.897 in Brush's default mode, 65 s, 2.05M splats. The changed Brush, in the same mode: 25.63 dB in 189 s with 1.02M splats, 26.15 in 541 s with 1.49M (next to builds).
**Result on the phone videos**, `--standard`, PLY rendered by Brush in its default mode, seed 42; the general weights of InstantGS (D-SSIM 0.65, L2 50) or those it uses on truck (1 and 15):
| | weights | PSNR | SSIM | launch to export | splats | changed Brush |
|---|---|---|---|---|---|---|
| IMG_2006 | general | 36.63 | 0.968 | 64 s | 0.91M | 36.50 in 73 s, 36.77 in 89 s, 37.29 in 184 s |
| | truck | 36.31 | 0.964 | 77 s | 1.44M | |
| IMG_2065 | general | 24.09 | 0.867 | 120 s | 2.90M | 25.88 in 108 s, 26.30 in 253 s |
| | truck | 24.55 | 0.886 | 116 s | 2.90M | |
IMG_2006 with seed 43 has 36.38 in our renderer (36.63 with seed 42): the first photo, of a wall that few others see, goes from 27.6 to 21.5 dB.
**Longer videos need more steps (`--longer`), not in InstantGS:** 8,592 views are 10 for each of the 861 photos of IMG_2065, against 39 on truck, and its close-ups stayed blurred. With three times the steps between the same events, 24.55 became 26.03 dB in Brush, and 26.54 in our renderer.
**Near splats:** those 0.5 dB were splats between 0.01 and 0.2 from the camera, which Brush draws and InstantGS does not: training never saw them, and they were a haze over 15 of 124 photos. With `--standard` they are now drawn from 0.01, and the two renderers agree:
| near splats drawn, seed 42, PLY in Brush | PSNR | SSIM | launch to export | splats | best of the changed Brush |
|---|---|---|---|---|---|
| IMG_2065, truck's weights, three times the steps | 26.46 | 0.906 | 211 s | 2.93M | 26.30, 0.911, 253 s |
| IMG_2006, general weights | 36.62 | 0.967 | 64 s | 0.91M | 37.29, 0.970, 184 s |
| truck | 26.21 | 0.897 | 65 s | 2.07M | 26.15, 0.898, 541 s |
**One set of weights for all scenes: truck's (D-SSIM 1, L2 15).** Release build, three times the steps, PSNR in our renderer:
| weights | IMG_2006 | the same without its first photo | IMG_2065 |
|---|---|---|---|
| general (0.65, 50) | 37.52, 132 s | 37.84 | 25.95, 167 s |
| between (0.8, 30) | 37.42, 142 s | 37.90 | 26.28, 166 s |
| truck's | 37.22, 150 s | 37.85 | 26.46; seed 43: 26.50, 171 s |
On IMG_2006 only the photo of the wall tells them apart, and it changes from run to run by 9 dB. Truck has 26.41 dB in 96 s with twice the steps. Chosen on the held-out photos, so a little optimistic. Timings before this table are of a debug build, where density control took 44 of 211 s on IMG_2065; now 2-5 s.
**More steps still help on IMG_2065:** five times InstantGS's have 26.93 dB, SSIM 0.913, 27.27 with the best factor per channel, in 263 s; three times, 26.50, 0.907, 26.80, in 171 s. The final recipe of the changed Brush: 26.94, 0.914, 27.15, in 263 s, and 26.07-26.13, 26.31-26.35, in 110-115 s. Its plain numbers use the exposure of the held-out photos, ours do not: compare those with the best factor. LPIPS (Brush's, VGG, every other held-out photo): ours 0.276 and 0.287, theirs 0.274 and 0.295, upstream Brush after 30,000 steps 0.293.
**Misplaced cameras and far points, fixed after the tables above:** the first photos of IMG_2006 show a bare wall, and the SfM placed them with 3 to 28 points, three of them far from all others. Not a place that few photos see, as first thought.
- The size of the scene, 1.1 times the largest distance of a camera from the mean as in 3DGS, was 63 instead of 6.5, and with it the learning rate of the positions. Cameras beyond 5 times the median distance no longer count (`Dataset.extent`). No change on IMG_2065 and truck, which have none.
- The first box of splats went around all the points of the SfM, the few very far ones too (270 units where 99% are within 25). It now leaves out 0.5% on each side of each axis.
- IMG_2006, three times the steps, seeds 42, 43, 44: 37.79, 37.61, 37.67 dB (38.22, 38.06, 38.05 with the best factor), against 36.91-37.22 (37.29-37.56) before; the photo of the wall 33-38 dB instead of 19-23. IMG_2065 and truck stay within 0.05 dB.
- Tried and removed: no training on photos with fewer than 30 points: 36.75 dB, the photo of the wall 11 dB.
**How many steps** (`Recipe.viewers`, which is `--standard`; seed 42, but the mean of three seeds for IMG_2006 at x3; in brackets with the best factor):
| | x1 | x2 | x3 | x5 | long run of the changed Brush |
|---|---|---|---|---|---|
| IMG_2006 | 36.97 (37.53), 64 s | 37.33 (37.78), 111 s | 37.69 (38.11), 159 s | | 37.28 (37.74), 193 s |
| IMG_2065 | | 25.99 (26.29), 118 s | 26.45 (26.75), 164 s | 27.00 (27.25), 264 s | 26.94 (27.15), 263 s |
| truck | 26.21 (26.27), 65 s | 26.38 (26.43), 95 s | 26.48 (26.53), 142 s | | 26.08, 481 s |
More steps always help: how long to train is a choice of time against quality, not a property of the scene. Two runs with the same settings differ by up to 0.2-0.3 dB on IMG_2006, so differences below that say nothing.
**As the app would run it:** `igs` shows `1234/4799 Steps` on a terminal, writes `export_<step>.ply` at the end and every `--export-every` steps, prints `Eval iter N: PSNR x, ssim y`, and fails with a message. Checked on a pseudo-terminal with the patterns of `Brush.swift`: the longest silence is 2.1 s, and SIGTERM stops it in 0.01 s with no partial file under an export's name.
**Looked at by Pietro** in SuperSplat, 2026-12-23: IMG_2065 (x5) and IMG_2006 (x3) are fine.
**Known exposures: tried and removed** (7e518f2). The render was multiplied by the gain that the training session had estimated for each photo from COLMAP's tracks. Scored with the best factor per channel for each photo, to be fair to both: IMG_2065 26.48 against 26.77-26.80, IMG_2006 37.24 against 37.56, truck 25.02 against 26.48. The first try was worse for two mistakes of mine, white pixels in the loss and renders cut at white before the gain; these numbers are after both fixes, which were not committed. Their trainer gains 0.15-0.4 dB from the same gains; why ours does not is not known.
**Limit on the splats (`--max-splats`), not in InstantGS:** IMG_2065 passed 4.4M at step 680 of 1,600 and was still growing. Beyond the limit only the splats with the largest gradients split. The runs above have 3M. Memory peaked at 26-28 GB there; with the photos read straight into the memory of the GPU, and buffers for 3.3M splats instead of 4M, at 22.6 GB, and on truck at 12.5 instead of 14.0 GB with the same scores. Two more changes bring the peak footprint to 13.4 GB on IMG_2065, 10.9 on truck and 10.5 on IMG_2006 (16.3 before), at the same speed (164, 94 and 151 s):
- the photos at full size are read from disk six steps ahead, instead of all being in memory; only the reduced ones stay;
- the buffers for the splats in view start at the limit on the splats and grow with what the steps really need, instead of having room for all the splats in all 8 views. A step that does not fit is skipped and changes nothing; none was in these runs.
**Known limit:** a tile keeps its first 8,192 splats; the longest list had 23,679, and some of the farthest splats got no gradient in those steps.
**Alternatives:** changing msplat, as first proposed to Pietro: its step is one view with Adam fused into the projection, and the recipe needs 8 views in a step, shared second moments and other statistics, so little would have stayed. Taken from others: sorting in tiles from msplat, one thread for 2x2 pixels from the raster lab of `exp/m3-fast-training`.
**Comparison planned:** with the changed Brush of `exp/m3-fast-training`, whose best runs today are truck 25.51 dB in 196 s and IMG_2065 25.55 dB in 144 s. It goes on only if truck reaches 25.7 dB in less than 5 minutes.
**Sources:** https://arxiv.org/abs/2612.29510, https://github.com/jonggul2/InstantGS (3badeb6), https://github.com/rayanht/msplat (1.1.4), Metal Shading Language Specification (2026-06-04) on forward progress and coherence.

## 2026-12-22: The new SfM trains as well as the old one on IMG_2065
**Status:** measured
**Context:** poses and reprojection errors of the new pipeline (Metal SIFT, matching and verification, our COLMAP) match the old ones, but no splat had been trained on them.
**Measured:** Brush `d43bd1e`, 30k steps, seed 42, refine every 1000, every 8th view held out, one run each:

| Poses | PSNR | SSIM | Splats | Far share | Held-out views |
|---|---|---|---|---|---|
| old (exhaustive matching, 986 images), 2026-12-14 | 25.66 | 0.904 | 2,135,250 | 9.0% | its own |
| new (`SfMStep` version 9, 985 images) | 25.51 | 0.903 | 2,134,209 | 9.4% | 124 |
| old without `IMG_2065_01314` (985 images) | 25.55 | 0.904 | 2,141,888 | 9.0% | the same 124 |

On the same views the two differ by 0.04 dB, as much as the four runs of 2026-12-14 among themselves: no loss from the new SfM.
**Seen by Pietro** in the app's editor on 2026-12-22, new and old: everything looks fine.
**Why the third run:** Brush holds out every 8th image in name order. The new model lacks one image, so from there on the choice shifts by one, and only 40 of 124 views were those of the old run. **Scores of two models compare only if they have the same images:** remove the difference with COLMAP's `image_deleter` first. That image had 10 observations, the minimum to be registered, so it comes and goes between runs.
**Not measured:** training time (Rust builds ran beside both runs), and version 10 of the step, which changes which pairs count as planar.
**Sources:** `video/check_own_colmap_2065`, `video/check_old_poses_2065`; `split_eval_every` in Brush's `brush-dataset/src/formats/mod.rs`.

## 2026-12-22: A pair is planar above 83% homography inliers, not COLMAP's 80%
**Status:** decided
**Context:** on IMG_2006 the mapper did more work on `GeometricVerifier`'s pairs than on `geometric_verifier`'s (open point of the merge, below). A planar pair keeps only the homography's inliers. When the mapper starts from such a pair, the first model is wrong: at 25-33 images the global bundle adjustment filters every camera, and the mapper starts again, 8-15 s later. COLMAP fits homographies on raw pixels; ours, on normalized points, have more inliers, so with the same 0.8 more pairs were planar (356 against 264-282), among them 269-282 and 269-283, two of the mapper's favorite starts (0.82 and 0.81).
**Cause checked:** swapping only the rows of those two pairs between databases, out of about 5,900, moves the effect: the work of the global bundle adjustments (residuals × iterations) halves on ours and doubles on COLMAP's.
**Decision:** `maxHomographyRatio` 0.83, `SfMStep` version 10. Planar pairs: 261 on IMG_2006 and 2,074 on IMG_2065 (COLMAP 2,139).
**Measured on IMG_2006 with the Metal SIFT,** app's own COLMAP, one run at a time, 5 runs each: 0.80 18-39 s (mean 34, 4 runs with a collapsed start), 0.83 18-30 s (mean 24, 1 run), `geometric_verifier` 18-43 s (mean 29, 3 runs). The start left at 0.83 is an ordinary pair (273-286): the mapper's choice varies between runs on the same database. IMG_2065 starts well with all three, 984 of 986 cameras in place (COLMAP 983), and one run of each shows no clear difference in work. Truck 251 of 251.
**Alternatives:** keeping the epipolar inliers of a planar pair when they are more, as COLMAP does with known focals: no collapsed start in 8 runs either, but it departs from COLMAP's shared-focal path; COLMAP's fit without normalization, a worse homography to keep a constant.
**Sources:** COLMAP 4.2.1 `two_view_geometry.cc` (`EstimateSharedFocalTwoViewGeometry`), `homography_matrix.cc`.

## 2026-12-22: Bundle adjustment on Metal waits for longer videos
**Status:** postponed by Pietro; it stays in the plan
**Context:** part 2 of `METAL_PORT.md` ports Caspar, COLMAP's CUDA bundle adjuster, to Metal. After the changes in our COLMAP build, global bundle adjustment takes about 28 of the 239 s of SfM on the 1001 frames of IMG_2065. The agent recommended stopping it.
**Decision:** C2-C5 are not started now, and are looked at again when the app is used on videos with more frames than IMG_2065, where global bundle adjustment weighs more.
**To measure then, before C2:** the share of global bundle adjustment on such a video. Above 1000 images COLMAP leaves the direct solver for the iterative one, which our changes do not cover: on the 986 images of IMG_2065 it was slower than Accelerate. Raising that limit is an option of the CPU solver and comes before a port.

## 2026-12-22: The app ships its own COLMAP, with everything it needs inside
**Status:** approved by Pietro ("facciamo una build nostra di colmap, metti tutto dentro l'app congelata")
**Context:** spike C1 made the mapper faster with changes inside Ceres. Homebrew's COLMAP could load a changed Ceres, but one more change is in COLMAP itself: before every bundle adjustment, local ones included, it verifies the whole reconstruction, about 2,000 times on IMG_2065.
**Decision:** COLMAP 4.2.1 built by `tools/colmap/build.sh` from the upstream tags and three patches: Ceres's new Schur elimination, the 3D points eliminated first and Accelerate in COLMAP's bundle adjustment, and no verification there. Ceres is linked in; the 80 libraries COLMAP loads are copied beside it with relative references, so nothing refers to Homebrew. Xcode copies the folder into the app's resources (137 MB). `ToolRunner.colmap()` takes that one, or outside the app the one `STUDIOCORE_COLMAP` names, and never an installed one. `SfMStep` asks for all threads above 3,000 residuals.
- **Frozen in git,** also approved by Pietro: `colmap-4.2.1-splat.tar.xz` (29 MB) and `libraries.txt` (package, version and SHA-256 of every file). `install.sh` extracts and checks it with nothing installed. Building again takes Homebrew's versions of that day and prints those that changed.
- `ToolIdentity` covers the executable and all its libraries. The recognition of steps recorded before tools had an identity is gone: it only knew Homebrew's build, which the app no longer runs.
**Measured,** quiet machine. The mapper on the same verified matches of IMG_2065: 240 s with Homebrew's COLMAP, 175 s with the changed Ceres alone, 106 s with this build; truck 44, 32 and 26 s. The whole step, version 9:

| Scene | Extraction | Matching, with loop pairs | Verification | Mapping | Total | Registered | Error | Cameras within 5°/5% |
|---|---|---|---|---|---|---|---|---|
| IMG_2065, 1001 frames | 16 s | 116 s | 3 s | 103 s | 239 s | 985 | 0.665 px | 984 of 986 |
| truck, 251 photos | 2 s | 59 s | 2 s | 27 s | 91 s | 251 | 0.564 px | 251 of 251 |
| IMG_2006, 250 frames | 3 s | 4 s | 1 s | 21 s | 30 s | 247 | 0.829 px | 247 of 247 |

Before today's work IMG_2065 took 19-22 min.
**Checked:** Ceres's tests of the Schur code on both paths; all StudioCore tests; the three scenes above and the app itself, on a copy of a project, with reading `/opt/homebrew` denied by `sandbox-exec`.
**Alternatives:** Homebrew's COLMAP with our Ceres through `DYLD_LIBRARY_PATH`: no build of COLMAP, but 69 s slower and dependent on Homebrew's upgrades. A list of packages alone, as in a `requirements.txt`: Homebrew installs only the latest versions. vcpkg pins versions but compiles every library.
**Licenses:** COLMAP and Ceres BSD-3; the texts of the libraries are in `licenses/`. CHOLMOD's supernodal part (SuiteSparse) is GPL, which matters only if the app is ever distributed.

## 2026-12-22: The SIFT and the verification branches are merged: `SfMStep` version 9
**Status:** done at Pietro's request, on `feat/m2-metal-sfm`
**Context:** two sessions changed `SfMStep` side by side, `feat/m2-metal-sift` (extraction) and `feat/m2-metal-verifier` (matching and verification), and both raised it from version 7 to 8.
**Decision:** version 9: outputs of the two versions 8 differ, and neither may pass for the merged step's. Extraction, matching and verification run on the GPU; COLMAP imports the images, maps and undistorts. `progress(in:)` reads only the mapper's lines now.
**Checked:** all tests; a project with four cameras (26 of 26 cameras as before the merge); cancelling during extraction and running again; IMG_2006: 245 of 250 images in the step's run and 247 in two repeats of its mapper, 245 of 247 and 247 of 247 cameras within 5°/5%.
**Open:** on IMG_2006 the mapper takes 42-56 s with the new verifier's geometries and 29-30 s with `geometric_verifier`'s, quiet machine, same images: it runs 33-41 global bundle adjustments instead of 21-29. Verification itself saves about 4 s there, so 250 frames come out slower; on the 1000 frames of IMG_2065 it saves 4 minutes. With the changed Ceres of spike C1 the same mapper takes 24-30 s, with the app's own COLMAP 27 s. More pairs are labelled planar or panoramic (360 against 265): explained and fixed, see "A pair is planar above 83% homography inliers".

## 2026-12-22: Spikes C0 and C1: the mapper's bundle adjustment was waiting on locks
**Status:** measured; shipped in our own COLMAP build, see above
**Context:** C0 and C1 of `METAL_PORT.md` ask where the mapper's bundle adjustment spends its time and whether Ceres on Accelerate removes most of it, before Caspar is ported to Metal.
**C0:** COLMAP 4.2.1 built from source is as fast as Homebrew's (240.0 and 240.4 s on IMG_2065) and gives the same model within its usual variation (983 and 985 images, 982 of 985 cameras within 5°/5% of each other). Bundle adjustment takes 131 s of the 240: 74 s in 83 global ones, 58 s in 1,956 local ones, which ran on one thread, being mostly below COLMAP's threshold of 50,000 residuals.
**C1:** one global bundle adjustment of the IMG_2065 model (986 images, 1.8 M observations, 8 steps, quiet machine, two rounds), always with the same final cost:

| Ceres 2.2.0 | Total | Linear solver |
|---|---|---|
| Homebrew's, as today | 11.5-12.6 s | 7.1-7.8 s |
| Accelerate, 3D points eliminated first | 8.2-8.3 s | 6.6-6.7 s |
| new elimination alone | 6.1-6.4 s | 1.7 s |
| all three | 3.2-3.7 s | 1.4-1.5 s |

- Forming the reduced system took 0.74 s per step, factorizing it 0.055 s. The frames of a video share one camera, so all threads added to the same blocks under one mutex. In the new elimination each thread has its own copy of the blocks shared by many points, and every other block row is written by one thread only.
- Left alone, Ceres eliminates a set that mixes 3D points with images that see few of them, and falls back to its code for blocks of any size. Asking for the points alone selects the specialized code.
- Lighter locks instead of the new elimination: slower (14.2-14.7 s). Fewer threads: no gain.
- On a busy machine SuiteSparse slowed down 5-6× and Accelerate about 2×, so the first ratios, taken with other jobs running, were far too good. Only the quiet runs count.

The whole mapper, Homebrew's COLMAP with the changed Ceres loaded through `DYLD_LIBRARY_PATH`, and local bundle adjustments on all threads above 3,000 residuals (quiet machine, one run each):

| Scene | Today | Changed Ceres | Registered | Error | Cameras within 5°/5% |
|---|---|---|---|---|---|
| IMG_2065 | 240 s | 175 s | 983 (985) | 0.665 px (0.666) | 981 of 986 (985) of the exhaustive model; 982 of 985 of today's |
| IMG_2006 | 30.6 s | 17.4 s | 247 (247) | 0.828 px (0.829) | 247 of 247 of today's, with a threshold of 10,000 |
| truck | 44.4 s | 32.4 s | 251 (251) | 0.564 px (0.564) | 251 of 251 of the 3DGS authors' model |

Bundle adjustment on IMG_2065 goes from 131 to 59 s. The threshold alone, with Homebrew's Ceres, gains nothing (30.8 s on IMG_2006). The other 116 s are COLMAP's own code on one thread: building the problems, triangulation, registration.
**Checked:** Ceres's tests of the Schur code, on both paths of the new elimination. Patches and build in `tools/colmap/`.
**Sources:** Ceres 2.2.0 (`schur_eliminator_impl.h`, `reorder_program.cc`); [Homebrew's formula](https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/c/ceres-solver.rb) for the Eigen 5 patches.

## 2026-12-22: S5 passes: SIFT on Metal is done
**Status:** checked (step S5 of `METAL_PORT.md`)
**Context:** the end-to-end check of `SfMStep` version 8 on the three scenes, with the machine in use for most of the time.
**Measured:** the whole step, with COLMAP's CPU features and version 7's mapper options as the baseline:

| Scene | Registered | Error | Cameras within 5°/5% | COLMAP's keypoints missing at 0.5 px |
|---|---|---|---|---|
| truck, 251 photos | 251 (251) | 0.564 px (0.574) | 251 of 251, against the 3DGS authors' model | 0 of 1.2 M (S3) |
| IMG_2006, 250 frames | 247 (247) | 0.829 px (0.830) | 245 of 247, against the model from COLMAP's features | 0 of 0.5 M |
| IMG_2065, 1001 frames | 984 (984) | 0.665 px (0.666) | 984 of 986, against the exhaustive model | 4 of 5.6 M |

Extraction of the 1001 frames inside the step, image copies, importer and database included: 16.4 s, against 141.5 s for `feature_extractor`, 8.6×.

## 2026-12-22: `SfMStep` extracts with the Metal SIFT
**Status:** decided (step S4 of `METAL_PORT.md`)
**Context:** the step ran `feature_extractor` on the CPU. S3 made the same features on the GPU; the database around them has to stay COLMAP's.
**Decision:** `feature_importer`, given an empty feature file per image, writes cameras, rigs, frames and images while `SIFTExtractor` works, and `ColmapDatabase.writeFeatures` then fills in keypoints and descriptors. The step's version is 8; the session working on geometric verification uses the same number, so projects recompute their SfM once for both changes. Images with a side over 3200 px are reduced first, as COLMAP does.
- Features go to images by name, compared whatever the Unicode form: the frames of `caffè.MOV` reached COLMAP with a decomposed name, and a comparison by bytes would have failed the step.
- From 3840 to 3200 px, the only reduction the app's settings lead to for video, many sums fall halfway between two grey levels. With ordinary arithmetic 86 of COLMAP's 79,195 keypoints had none of ours within 0.5 px; with OpenImageIO's own operations, fused multiply-adds included, none.
**Measured:**
- A mixed project of 38 images (video frames under an accented name, photos with and without EXIF, photos of 3840 px): every table `feature_extractor` fills has the same rows, and cameras, focal lengths and grouping are equal.
- IMG_2006, step from start to end: 247 of 250 images, 0.829 px, 245 of 247 cameras within 5°/5% of the model from COLMAP's features. Extraction takes 3.4 s, database included, on a machine in use.
- 90 truck photos through frames, blur, SfM and undistortion: 90 registered, 0.487 px. Cancelled during extraction, the step returns in 0.03 s, leaves no COLMAP process and runs again.
**Alternatives:** writing COLMAP's camera, rig and frame rows ourselves: no second decoding of the images, but its EXIF and camera rules would be ours to keep in step with COLMAP's. Reducing with Accelerate: another filter, so other features.
**Sources:** COLMAP 4.2.1 (`feature_extraction.cc`, `bitmap.cc`); OpenImageIO 3.2.3.0 ([`imagebufalgo_xform.cpp`](https://github.com/AcademySoftwareFoundation/OpenImageIO/blob/v3.2.3.0/src/libOpenImageIO/imagebufalgo_xform.cpp), `filter.cpp`).

## 2026-12-22: SIFT on Metal in StudioCore: 10× COLMAP's CPU extraction, same features
**Status:** decided (step S3 of `METAL_PORT.md`)
**Context:** S3 ports COLMAP's CPU SIFT (VLFeat, COLMAP's defaults) to Metal as `SIFTExtractor`. `SfMStep` uses it from S4 on.
**Decision:** the GPU makes grey and upsamples, builds the four octaves, finds extrema, assigns orientations and describes; the sub-pixel refinement stays on the CPU, in double as in VLFeat. All octaves go into one command buffer, so an image waits for the GPU three times instead of four times per octave as in kryuchenko's port, and the levels COLMAP would drop above 8192 keypoints are dropped before orientations and descriptors. Four images in flight.
**Measured** with `RealSIFTCheck` on JPEGs, quiet machine, decoding included and writing to the database not:

| Images | Time | COLMAP's keypoints without one of ours within 0.5 px |
|---|---|---|
| 1001 frames of IMG_2065 | 13.8 s (COLMAP 141.5 s, kryuchenko's port 28.6 s, both with the database) | 4 of 5,639,282 |
| 250 frames of IMG_2006 | 3.2 s | 0 of 510,385 |
| truck, 251 photos | 1.6 s | 0 of 1,179,897 |

Images in flight, 100 IMG_2065 frames, best of two rounds: 1: 2.81 s, 2: 1.73 s, 3: 1.52 s, 4: 1.39 s, 6: 1.35 s, 8: 1.35 s. With four, the whole test process peaks at 1.5 GB on 1080×1920 frames.
**Alternatives:** refinement on the GPU: float32 only, and it is not what takes the time. A crop of truck as the test fixture, as planned: the Tanks and Temples license page names CC BY 4.0 but allows only non-commercial research, so the fixture is a texture made by `spike/scripts/make_sift_fixture.py` with COLMAP's features of it (same 1056 features, same order); real frames are covered by `RealSIFTCheck`.
**Sources:** VLFeat's `sift.c` in COLMAP 4.2.1; [kryuchenko/colmap-metal](https://github.com/kryuchenko/colmap-metal); [Tanks and Temples license](https://tanksandtemples.org/license).

## 2026-12-22: JPEGs for the Metal SIFT are decoded by a frozen libjpeg-turbo
**Status:** approved by Pietro
**Context:** COLMAP decodes JPEG with libjpeg-turbo (through OpenImageIO), macOS with ImageIO. On four sampled frames the two differ on 9-15% of the grey pixels, by up to 10 levels, and the ImageIO options tried on one frame did not remove the difference; on 100 IMG_2065 frames 6.1% of COLMAP's keypoints had none within 0.5 px on ImageIO's pixels, so S5's 99% could not pass.
**Decision:** libjpeg-turbo in StudioCore, frozen as Pietro asked: version 3.2.1, the static library of Homebrew's bottle (944 KB, arm64, macOS 27, SHA-256 `b6430f76…0a9fc`), in `StudioCore/Vendor/CTurboJPEG.xcframework` with its license beside it. Only `SIFTExtractor.Image` uses it; frames, blur and the app stay on ImageIO.
**Alternatives:** ImageIO, with the 99% checked on identical pixels: no dependency, and IMG_2006 came out as good (247 images, 245 of 247 cameras within 5°/5%), but it changes a Verify criterion. Linking Homebrew's library with `brew pin jpeg-turbo`: 22 installed formulae depend on it, and Homebrew refuses to install or upgrade any that needs a newer version than a pinned one (`formula_installer.rb`). COLMAP keeps loading Homebrew's library, so an upgrade could in principle move the two apart; `RealSIFTCheck` would show it.
**Sources:** measurements above; [libjpeg-turbo](https://libjpeg-turbo.org/), `turbojpeg.h` (accurate DCT and smooth upsampling are the defaults).

## 2026-12-22: Spikes S1 and S2 pass: SIFT on Metal goes ahead
**Status:** decided (the checks are those of `METAL_PORT.md`)
**Context:** before writing our own Metal SIFT, S1 measures the existing port (kryuchenko/colmap-metal) and S2 checks that COLMAP accepts features it did not extract.
**Measured, S1:** the fork's two SIFT commits (b864e297, 3d0c43e8) applied to COLMAP 4.2.1 instead of its development `main`, so the database is the one Homebrew's COLMAP reads. Built in `spike/tools/colmap-4.2.1-metal-sift` (145 s; no CUDA, GUI, MVS, CGAL or ONNX).

| Extraction, quiet machine | CPU (Homebrew) | Metal, 1 extractor | 4 extractors | 8 extractors |
|---|---|---|---|---|
| 100 frames of IMG_2065, two rounds | 15.9, 14.5 s | 7.6, 7.5 s | 3.0, 3.0 s | 2.9, 3.0 s |
| 1000 frames, one round | 141.5 s | | 28.6 s (4.9×) | |

Several extractors share the GPU with `--FeatureExtraction.gpu_index 0,0,0,0`. Against the CPU features (`spike/scripts/compare_sift.py`), on truck, the 250 IMG_2006 frames and the 1000 of IMG_2065 (7.3M keypoints), two keypoints have no Metal keypoint within 0.5 px, and 99.998% or more also agree in orientation and scale; descriptor distance 0 at the median and at most 1.4 at the 95th percentile (norm 512). `SfMStep` on the Metal features, the rest unchanged:

| | Images | Error | Cameras within 5°/5% |
|---|---|---|---|
| truck | 251 of 251 | 0.563 px | 251 of 251 of the 3DGS authors' model |
| IMG_2006 | 247 of 250 | 0.829 px (CPU features: 247, 0.830 px) | 246 of 247 of the model from CPU features |
| IMG_2065 | 984 of 1001 | 0.665 px | 984 of 986 of the exhaustive model |

**Measured, S2:** `feature_importer` with an empty file per image (`0 128`) takes 7.1 s on the 1000 frames, on a loaded machine, and makes the same tables, row counts and camera as `feature_extractor`. With features and matches put in from Python (`spike/scripts/replace_features.py`), `geometric_verifier` and `mapper` give 247 images of IMG_2006 at 0.829 px, 246 of 247 cameras within 5°/5%.
**Decision:** go on with S3. It has to keep several frames in flight: with one, the port is 2× faster than the CPU, below the 4× of the check. S4 creates COLMAP's rows with `feature_importer`.
**Alternatives:** writing COLMAP's rows ourselves: not needed at 7 s.
**Sources:** the runs above; [kryuchenko/colmap-metal](https://github.com/kryuchenko/colmap-metal). The reconstructions ran under `nice` with other jobs on the machine, so their stage times are not recorded.
## 2026-12-22: StudioCore is optimized in Debug builds too
**Status:** decided
**Context:** the app is run from Debug builds. There the verifier's refinement, plain Swift arithmetic, was still at half of the 32,188 pairs of IMG_2065 after 5 minutes, slower than COLMAP; in release it takes 3 s. Seen by Pietro in the app: the checks had all been timed in release.
**Decision:** `-O` for the `StudioCore` target in Debug (`unsafeFlags`, which SwiftPM allows in a local package). The same pairs take 2.9 s in a Debug test build and 4 s in the app. The app's own code and the other targets stay unoptimized. Stepping through StudioCore in the debugger gets harder: remove the flag for that.
**Alternatives:** running the app from Release builds, which loses the `-openProject` test arguments and changes everyone's commands; a separate optimized target for the arithmetic, more structure for the same effect.
**Sources:** `sample` on the running app: almost all the time in `normalEquations`.

## 2026-12-22: Matches are verified on the GPU, without `geometric_verifier`
**Status:** approved by Pietro (route C of `METAL_MATCHING.md`; the agent recommended fewer trials first)
**Context:** verification took 4.1-6.3 min on 1000 frames, 88% of it on pairs without a geometry, where COLMAP runs all 10,000 trials of a double-precision 6-point solver.
**Decision:** `GeometricVerifier` replaces COLMAP's command, `SfMStep` version 8. Metal draws and scores the samples in float32 (7-point fundamental matrices, 4-point homographies); the CPU refines the best ones in double precision as COLMAP's models and takes COLMAP's decisions. IMG_2065: 3.1 s instead of 246 s, 984 of 986 cameras in place; IMG_2006 whole on 8 of 8 seeds; truck 251 of 251. Runs are now repeatable.
**Parameters chosen from data,** on IMG_2065 with the exhaustive model's poses as judge (`spike/scripts/pair_truth.py`), then checked on IMG_2006 and truck: 16 candidates refined for a weak pair (4 lost 225 pairs, 16 lost 93, COLMAP against itself 83), 4 once a pair has 30 inliers (2.9 s instead of 7.9 with the same pairs), and no estimated focal below a quarter of the image size (without it 222 wrong pairs instead of 58). Four times the trials or twice the candidates add 22-45 right pairs, all weak, and 8-9 wrong ones: not adopted.
**Acceptance:** first set at 99% of COLMAP's pairs, which COLMAP itself misses on truck (1.2-1.9% change between two runs). Now no pair with 25 or more inliers may differ, and the totals must agree within 2%.
**Alternatives:** `--TwoViewGeometry.max_num_trials 2000` (71 s, one line); a GPU filter before COLMAP (about 45 s; `spike/scripts/pair_filter.py`); COLMAP's own solvers in Metal (31×31 elimination and a degree-15 polynomial, not feasible in float32).
**Sources:** `METAL_MATCHING.md`.

## 2026-12-22: The GPU matcher runs one fused kernel
**Status:** approved by Pietro
**Context:** matching was the longest stage left before the mapper: 4.5 min on 1000 frames with the loop pass. `GPUMatcher` computed A·Bᵀ and B·Aᵀ, stored both and read them back, one pair at a time for loop pairs.
**Decision:** one kernel multiplies blocks of 32 × 32 descriptors with `simdgroup_matrix` and keeps the best two products per row; the second direction runs only for the features the first one chose. Any set of pairs goes into one dispatch. Same matches bit for bit, 106 s on 1000 frames with the loop pass. `Options.maxMatrixElements` is replaced by `productsPerBatch`. Supersedes "GPU matcher on MPSMatrixMultiplication and a top-2 kernel".
**Alternatives:** descriptors kept as uint8 and converted in threadgroup memory (2.4 against 2.9 TFLOPS); fast math (no gain); plain dot products as in kryuchenko/colmap-metal (0.44 TFLOPS).
**Sources:** `METAL_MATCHING.md`.

## 2026-12-22: SIFT and bundle adjustment on Metal enter M2; SIFT is our own code
**Status:** approved by Pietro
**Context:** COLMAP's GPU code is CUDA only. On 1000 frames SIFT extraction takes 2.3-2.9 min and global bundle adjustment 3.3 min, both on the CPU. The plan is in `METAL_PORT.md`. It reverses M0's choice not to port COLMAP's CUDA code, made when extraction took ~30 s on 250 frames.
**Decision:** the work is a follow-up of M2, with the S5, C2 and C4 checks of `METAL_PORT.md` as Verify criteria in `PLAN.md`. SIFT ships as our own Metal code in StudioCore (route A): a port of COLMAP's CPU path (VLFeat, BSD-2-Clause) after kryuchenko/colmap-metal (COLMAP's BSD license), writing into the COLMAP database; Homebrew's COLMAP stays. Matching and geometric verification are worked on from another account and stay out of this plan.
**Alternatives:** route B, a COLMAP build with that fork's extractor shipped with the app: less code, but a COLMAP build to maintain for about 2 minutes per 1000 frames.
**Sources:** `METAL_PORT.md`.

## 2026-12-22: Global bundle adjustment leaves out redundant points and runs after 30% growth
**Status:** decided (Pietro asked to measure the mapper's options)
**Context:** with loop pairs, mapping is the longest stage of a long video's SfM (10-14 min on the 1000 frames of IMG_2065), and global bundle adjustment takes 69-84% of it (time from each "Global bundle adjustment" log line to the next). COLMAP's FAQ gives two levers: landmark pruning (`--Mapper.ba_global_ignore_redundant_points3D 1`, experimental, off by default) and fewer global bundle adjustments (`ba_global_frames_ratio` and `ba_global_points_ratio`, 1.1 by default: one after every 10% of growth).
**Measured:** the incremental mapper with `SfMStep`'s options plus each variant, on copies of two verified databases: IMG_2065 (1000 frames, the app's loop pairs) and IMG_2006 (250 frames, sequential plus loop pairs), in `video/exp_mapper_options`. Times are from a second round: the first overlapped another session's jobs (load average near 20), and the second still had 1-3 cores of other work at times.

| Variant | IMG_2065 | of which global BA | IMG_2006 |
|---|---|---|---|
| current options | 15.6 min | 13.1 min | 151 s |
| pruning | 9.6 min | 6.5 min | 93 s |
| ratio 1.3 | 7.3 min | 4.6 min | 121 s |
| both | 5.9 min | 3.3 min | 85 s |

Every variant registers the same images (984 and 247). Against the model with the current options, all cameras are within 5°/5%, median 0.02-0.07°; against the exhaustive model of IMG_2065, 984 of 986, median 0.05-0.06°, as with the current options. Pruning raises the mean reprojection error from 0.660 to 0.666 px and from 0.823 to 0.830 px; the point counts change by under 0.1%.
**Decision:** both, as `SfMStep.mapperOptions`; `SfMStep` version 7, on the same unmerged branch as version 6, so projects recompute their SfM once. Checked through `RealSfMCheck` on truck (photos, every pair): 251 of 251 images, 63,540 points, 0.574 px, mapping 1.0 min, all 251 cameras within 5°/5% of the 3DGS authors' model, median 0.07°.
**Alternatives:** pruning alone (1.6×); the ratio alone (1.25× on IMG_2006, 2.1× on IMG_2065, and 16.4 min in the loaded first round); larger ratios, not tried. A GPU bundle adjustment: COLMAP's Caspar needs CUDA, and porting it to Metal was discussed with Pietro; with these options global bundle adjustment is 3.3 of the 5.9 min on 1000 frames, so a port would now save a few minutes.
**Sources:** [COLMAP FAQ](https://colmap.github.io/faq.html) (landmark pruning, frequency of global bundle adjustment); [OSVplat issue #19](https://github.com/pgodlews/OSVplat/issues/19) (global BA from 21.1 to 11.0 min with pruning, 1.07 to 1.10 px); `video/exp_mapper_options` (`runs.txt`, `clean_runs.txt`, mapper logs), deleted on 2026-12-22 at Pietro's request; the truck output was deleted after the check.

## 2026-12-22: Automatic matching of video adds loop pairs from a preemptive pass
**Status:** approved by Pietro
**Context:** sequential pairs alone split the 1000 frames of IMG_2065 into three models, and matching every pair took 3 h 13 min. A preemptive pass found loop pairs that joined it with the exhaustive model's poses, and did not fold IMG_2006 (see "Long videos: sequential pairs split IMG_2065…").
**Decision:** `SfMStep` version 6. With `Matcher.automatic` and any frame from a video, the GPU matcher matches every pair on the 512 largest-scale features of its images (`ColmapDatabase.keypointScales`, COLMAP's `FeatureKeypoint::ComputeScale`) and keeps the pairs with 8 or more matches (`SfMStep.loopPairs`); those join the sequential pairs, each pair once (`joinedPartners`), and are matched in full. Verification and the mapper are unchanged. Photos still match every pair, mixed projects get loop pairs too, and the explicit Sequential and Exhaustive choices are unchanged. The app shows the pass as "Finding loop pairs". `Matcher` keeps its cases, so neither the public API nor `project.json` changes; the internal `pairing(_:for:)` replaces `matcher(_:for:)`. The version bump makes every project, photo projects included, recompute its SfM once.
**Checked:** unit tests for the scales, the selection of the largest features, the pass on synthetic descriptors and the joined partners. `RealLoopPairsCheck` on the IMG_2065 database: the same 30,639 pairs as `preemptive_recall.py`, in 45 s (release). End to end in the app (Debug build) on an APFS clone of `video/exp_2065_1000x4_exh`, with the matcher set to Automatic and a sparse stand-in for the missing video (`video/check_loops_2065`): frames and blur skipped; SfM 29 min 39 s, of which feature extraction 2.9 min, loop pairs and matching 6.6 min (Debug build), verification of 32,188 pairs 6.2 min and mapping 13.9 min; undistortion 12 s. One model of 984 of 1001 images, 281,003 points, 0.66 px; 984 of 986 cameras within 5°/5% of the exhaustive model, median 0.06°. Another session's Python jobs kept the load average near 20 during the run, hence the longer verification and mapping than in the experiment (4.1 and 9.9 min). The window showed the new stage during the pass.
**Alternatives:** exhaustive matching for video (3 h 13 min on 1000 frames); COLMAP's vocabulary tree (faiss aborts in this build); porting COLMAP stages to Metal, which Pietro offered. With loop pairs, the CPU stages of a 1000-frame SfM are feature extraction (2-3 min), verification (4-6 min) and mapping (10-14 min). Unofficial forks put SIFT on Metal ([kryuchenko/colmap-metal](https://github.com/kryuchenko/colmap-metal), [byplay-io/colmap-metal](https://github.com/byplay-io/colmap-metal), about 6× by its own benchmark); for bundle adjustment there is only a proof of concept ([SeedeXR/colmap](https://github.com/SeedeXR/colmap/pull/2)); upstream has a draft for dense stereo only ([#4663](https://github.com/colmap/colmap/pull/4663)). A fork means building and keeping our own COLMAP to save about 2 minutes; the mapper's options and the raw-match threshold come first.
**Sources:** [Wu, Towards linear-time incremental structure from motion](https://grail.cs.washington.edu/wp-content/uploads/2015/08/wu2013tli.pdf); the experiments below; `video/check_loops_2065` (`project.json`, `colmap/logs`), deleted on 2026-12-22 at Pietro's request.

## 2026-12-22: Long videos: sequential pairs split IMG_2065, preemptive loop pairs join it in a tenth of the time
**Status:** decided (experiment; nothing changed in the app)
**Context:** Pietro asked whether the pipeline can be faster. The exhaustive SfM of the 1000 frames of IMG_2065 took 3 h 13 min: feature extraction 2.3 min, GPU matching 55 min, verification 2 h, mapping 13.1 min (2026-12-14). The video is gone, so every variant starts from that run's database: the GPU matcher matches each pair on its own and drops pairs under 15 matches, so the raw matches of a subset of pairs are those a run on that subset would write. `spike/scripts/sequential_pairs_db.py` copies the database keeping a set of pairs and drops every verified geometry; `geometric_verifier` and `mapper` then run with `SfMStep`'s options.
**Sequential pairs only** (overlap 10, the app's automatic choice for video): 8,987 pairs, 7,553 with 15+ raw matches; verification 1.0 min, mapping 15.0 min. Three models: 455 images (0-70 s and 176-230 s, joined through the sequential pairs 256 and 512 frames apart), 395 (70-175 s) and 150 (230-270 s). Each agrees with the exhaustive model where both have cameras (median 0.19-0.32°, 96-100% of its cameras within 5°/5%). The breaks are on turns: through sequential verified pairs 995 of the 1001 images are connected, but too few inliers cross the turns for registration. The exhaustive model is held together by 13,807 verified pairs more than 50 frames apart, of which the sequential pairs hold 91.
**Preemptive matching** (Wu, 3DV 2013; `spike/scripts/preemptive_recall.py`): every pair matched on the h largest-scale features of its images with `GPUMatcher`'s rule, and the pairs with at least t matches taken as loop candidates, joined with the sequential pairs. Share of the exhaustive verified pairs kept:

| h, t | Candidates | Verified kept | Far kept | Far with 100+ inliers kept |
|---|---|---|---|---|
| 128, 4 | 25,672 | 46.7% | 19.9% | 26.1% |
| 256, 4 | 67,732 | 64.0% | 41.6% | 49.3% |
| 512, 4 | 190,083 | 88.4% | 80.2% | 91.7% |
| 512, 6 | 71,700 | 78.0% | 64.1% | 84.3% |
| 512, 8 | 30,639 | 69.0% | 50.7% | 75.7% |

On this capture large-scale features predict verification worse than the raw counts of full matching do (a threshold of 25 raw matches keeps 99.8% of the far pairs, see "Raw match counts tell which exhaustive pairs will verify").
**Sequential plus preemptive, h 512, t 8:** 35,703 pairs, 32,188 with 15+ raw matches; verification 4.1 min, mapping 9.9 min. One model of 985 of 1001 images (exhaustive: 986), 281,183 points, 0.66 px. Against the exhaustive model 984 of 986 cameras are within 5°/5%, median 0.05° and 0.07% of the radius, closer than two COLMAP mappers agreed on IMG_2006 (0.09°): half the loop pairs were enough. End to end, estimated: extraction 2.3 min, the preemptive pass under a minute (0.8% of the products of full matching; 52 s in the PyTorch script), full matching of the 35,703 pairs about 4 min at the exhaustive run's rate, verification 4.1, mapping 9.9. About 21 min instead of 3 h 13 min. No training: the poses agree more closely than two mappers on the same matches do.
**Checked on IMG_2006, at Pietro's request:** the risk of loop pairs is a false loop closure, and IMG_2006 is where exhaustive pairs folded the global mapper's model (2026-12-10). Same procedure, h 512 and t 8, against the sequential model as reference; verification is unseeded, so several draws.
- The M0 spike database (`spike/data/iphone_2006/colmap/database.db`, 227 frames matched exhaustively): sequential 223 images; pre-check (3 draws) and every pair (3 draws) 223 images each, all 223 within 5°/5% of the sequential model, median 0.08-0.12°. Not the hard case: the M0 global model of the same frames has 219 of 223 right.
- The 250 frames the app selected on 2026-12-10 (`video/loopmap_2006/images`), rebuilt as photos through `RealSfMCheck`: exhaustive GPU matching and the current mapper, 247 of 250 images in 205 s (`video/exp_2006_250_exh`). On a copy, the global mapper on every pair folds again: 186 of 245 cameras within 5°/5% of the sequential model (75.9%). The incremental mapper: sequential 245 images; pre-check 247 in 3 of 3 draws; every pair 247 in 2 draws and in the app run; each 245 of 245 within 5°/5% of the sequential model, median 0.14-0.19° and about 1% of the radius. The models with loop pairs agree with each other within 0.02-0.05° and 0.13-0.19% of the radius, so that 1% is drift in the sequential model, which the loop pairs remove. The pre-check took 6,746 of 31,125 pairs and kept 90.9% of the verified pairs and all 528 far ones with 100+ inliers (15+ frames apart).

So the pre-check pairs fold neither capture with the incremental mapper, and on IMG_2006 even every pair is safe with it. On a short video they cost little: verification 4-8 s instead of 2, mapping 66-173 s against 87 s (noisy), and the mapper also builds a second model of 3-4 leftover frames, which the app lists as a second model. Train and truck are not rerun: the incremental mapper already placed every camera right on all their exhaustive pairs (2026-12-10), and the pre-check keeps a subset of those. Putting the pre-check in the app waits for Pietro. For photos, the raw threshold of 25 and one product instead of two in `GPUMatcher` stay the cheaper changes.
**Sources:** [Wu, Towards linear-time incremental structure from motion](https://grail.cs.washington.edu/wp-content/uploads/2015/08/wu2013tli.pdf); `video/exp_2065_seq` and `video/exp_2065_pre512t8` (COLMAP logs, `run.log`, `preemptive_recall.txt`); `video/exp_2006_preemptive` (`runs.txt`, `250/runs.txt`, `preemptive_recall.txt`, logs per variant) and `video/exp_2006_250_exh`; `spike/scripts/pose_check.py`. The four folders were deleted on 2026-12-22 at Pietro's request; `sequential_pairs_db.py` and `preemptive_recall.py` rebuild them from `video/exp_2065_1000x4_exh/colmap/database.db`, `spike/data/iphone_2006/colmap/database.db` and, through `RealSfMCheck`, `video/loopmap_2006/images`.

## 2026-12-22: A training run that ends without its last export fails
**Status:** decided
**Context:** brush-cli at `d43bd1e` detaches the trainer's join handle, so a panic during training ends the run as a normal end would: it prints "Done training!" and exits 0. The app recorded such a run as done, with whatever snapshots it had exported. Fixed upstream on 2026-12-16 (#582, exit code 101), after our pin.
**Decision:** `Brush.train` fails with `BrushError.missingLastExport` when brush-cli exits 0 without the export of the last step. Brush exports the last step whatever the export interval (`iter % export_every == 0 || (is_last_step && lod_levels == 0)` in `brush-process/src/train_stream.rs`; we set no LOD levels), and pruning never deletes the newest export. `RealBrushCheck` passes on truck with the check (300 steps, 15.7 dB).
**Alternatives:** rebuilding Brush at `28ee6ee` (#582 and a serde_json bump): a new trainer build and hash, and the offline vendored copy to redo, for what three lines on our side cover; the check also catches any other early exit.
**Sources:** [Brush PR #582](https://github.com/ArthurBrussee/brush/pull/582); Brush `d43bd1e`, `brush-process/src/train_stream.rs`.

## 2026-12-22: Brush runs can set the refine interval; IMG_2065 trained at 1000 and at 200
**Status:** approved by Pietro, to try; the default stays Brush's 200 until he has compared the two runs below in the editor
**Context:** on 2026-12-14, `--refine-every 1000` on the 986 images of IMG_2065 halved splats and time at the same held-out PSNR (25.66 against 25.69 dB), and cut the far share from 23.6% to 9.0%. Pietro asked to try it in the app.
**Decision:** `Brush.Parameters.refineEvery`, optional: nil keeps Brush's 200 and lets older `run.json` decode; a value passes `--refine-every`. The Training view offers 200 (the default), 500 and 1,000 steps, plus the newest run's value if it is another; a run row shows "refine N" when one was set. The debug build takes `-trainRefineEvery`. Two 30k runs from the app on `video/exp_2065_1000x4_exh`, seed 42, SH 3, on every image, as the app run of 2026-12-14 whose last export had been deleted:

| Run | Refine every | Splats | Opaque | Far share | Last export | Time |
|---|---|---|---|---|---|---|
| `20261222-013205` | 200 | 4,524,430 | 390,324 | 25.2% | 1,018 MiB | 57 min |
| `20261222-005724` | 1,000 | 2,133,696 | 644,450 | 9.2% | 480 MiB | 32 min |

Splat counts and far shares repeat those of 2026-12-14 (4,520,117 splats for that app run; 2,135,250 and 9.0% for `refine1000`). The times are longer than then (46 and 23 min) because tests, builds and another session's jobs shared the machine. Both last exports are in the Editor tab: select the two and choose Compare. Making 1000 the default, or making the interval follow the image count as Brush's help suggests, waits for that look.
**Sources:** `video/exp_2065_1000x4_exh/runs/*/run.json` and `train.log`; `spike/scripts/floater_proxy.py`.

## 2026-12-22: Abandoned tools and data deleted
**Status:** approved by Pietro
**Context:** the project folder took 44 GB, 26 GB of it in build caches and the tools of closed experiments.
**Decision:** deleted `spike/tools/src/brush-depth` (11 GB, almost all its cargo `target`) and `spike/tools/brush-depth-f626ea1`, the depth experiment of 2026-12-15, keeping the merge of PR #497 as `spike/tools/brush-depth-f626ea1.patch` (89 KB, `git am` onto Brush `d43bd1e`); `spike/tools/src/brush-main/target` (4.5 GB of cargo cache); `spike/tools/loopmap` and `spike/tools/loopmap_ckpt` (5.1 GB, kept as a fallback on 2026-12-10; the weights download again from Hugging Face after accepting their license); `spike/runs` (2.6 GB, the M0 trainer runs, whose numbers are in `PLAN.md`); `spike/data/tandt_download` (`tandt_db.zip`, already extracted into `spike/data/tandt` and `spike/data/holdout`) and `spike/data/iphone_1992` (the first capture, dropped in M0); `spike/tools/brush-v0.3.0` and `spike/tools/src/brush-v0.3.0` (the M0 comparison only); the worktree `.claude/worktrees/m3-training` (branch `docs/m4-m5-acceptance`, merged into `main`; the branch stays). The folder went from 44 to 18 GB. `spike/scripts/bench_trainers.sh` and `loopmap_poses.py` need their tools fetched again to run.
**Kept:** `spike/tools/brush-main-d43bd1e` (the offline rebuild of the Risks in `PLAN.md`), the SuperSplat build (bundled in the app), msplat (the fallback trainer), `spike/.venv`, the datasets the checks use, and every project in `video/`.

## 2026-12-22: Raw match counts tell which exhaustive pairs will verify
**Status:** decided (analysis only; nothing changed)
**Context:** the 1000-frame exhaustive SfM of IMG_2065 spent 2 h 1 min of its 3 h 13 min in `geometric_verifier` (2026-12-14).
**Measured** on `video/exp_2065_1000x4_exh/colmap/database.db`: the GPU matcher compared 500,500 pairs, 362,518 had at least 15 mutual matches and went to verification, and 27,976 (7.7%) came out with at least 15 inliers. Keeping only pairs with more raw matches, the share of verified pairs kept, overall and for pairs more than 50 frames apart (13,807 loop closures, about 13 s of video):

| Raw matches at least | Pairs to verify | Verified kept | Far verified kept |
|---|---|---|---|
| 15 (now) | 362,518 | 100% | 100% |
| 20 | 271,017 | 99.97% | 99.99% |
| 25 | 184,875 | 99.73% | 99.80% |
| 30 | 118,264 | 98.72% | 98.94% |
| 40 | 48,191 | 93.32% | 92.24% |

Sequential pairs plus the k pairs with the most raw matches per image do worse: frames close in time fill the k places, and k = 10 to 80 keeps 14% to 92% of the non-sequential verified pairs.
**Proposal, not applied:** a threshold of 25 or 30 raw matches in `SfMStep` before verification (not in `GPUMatcher`, which must keep COLMAP's rule), checked by running the mapper on a filtered copy of that database. A second saving: `GPUMatcher` computes both A·Bᵀ and B·Aᵀ, where one product and a row-wise top-2 would halve the FLOPs of the 55 min of matching.
**Sources:** the database above, queried read-only with `sqlite3`.

## 2026-12-22: Sources must be videos or photos, and can be removed
**Status:** decided
**Context:** drag and drop imported any file; the frames step then failed on every run, and a source could only be taken out by editing `project.json`.
**Decision:** `importSource` refuses a file whose extension is neither a movie nor an image type (`SourceKind`, the rule the frames step applies) with `ProjectError.unsupportedSource`. `removeSource(path:)` deletes the copy in `source/`, then the record: the frames step reads every file in `source/`, so a file left without its record would still be extracted. The app offers Remove from Project… in a source's context menu, after a confirmation. Not checked by clicking: opening a context menu needs the Accessibility permission (2026-12-10).

## 2026-12-22: COLMAP's build enters the SfM and undistort fingerprints
**Status:** approved by Pietro, with the one-time migration
**Context:** a step's fingerprint covered its id, version, parameters and upstream, not the COLMAP that ran it. COLMAP 4.2.1_5 is pinned in Homebrew, but its dependencies keep upgrading and a pin can be lost; outputs of another build would have looked current. `run.json` already records the trainer's hash for the same reason.
**Decision:** `PipelineStep.toolIdentity()` (nil by default) enters the fingerprint as `tool`, left out of the JSON when nil, so the frames and blur fingerprints do not change. `SfMStep` and `UndistortStep` return `ToolIdentity.colmap`: the line `colmap version` prints, and a SHA-256 over the executable and the `libcolmap*.dylib` in the `lib` folder beside its `bin`, symlinks resolved. Homebrew's `colmap` is a 690 KB launcher linking 22 `libcolmap_*` libraries (31 MB) of its keg, so the executable alone would say little. The libraries of other formulae (Ceres, Boost, Qt, SuiteSparse…) are left out: they upgrade with unrelated tools, and each upgrade would rerun SfM (3 h on the 1000 frames of IMG_2065). `sfm.json` records the identity (`colmap`, optional, so older reports still decode); `SfMStep` stays at version 5, since the models do not change. The identity takes 0.15 s, about 2 s on the first call after a while (COLMAP loads its libraries).
**Migration:** a step recorded before this change (its fingerprint equal to the old formula along the old chain) is re-signed instead of recomputed when the installed build has the hash of the pinned 4.2.1_5 (`d43de11c…a488`), the only build used since 2026-12-09; any other build recomputes it. Checked on APFS clones of `video/camera` and `video/exp_2065_1000x4_exh`: frames and blur kept their fingerprints, SfM and undistort were re-signed, no step ran, and a second run was up to date too. Both projects have had an empty `source/` since 2026-12-17 (the video was removed to save space), so their pipeline stops at `missingSource` until `IMG_2065.MOV` is back; the check used a sparse file with the recorded size and date.
**Alternatives:** the executable alone (misses a rebuild that leaves the launcher unchanged); every Homebrew library COLMAP loads (reruns SfM after unrelated upgrades); no migration (every project recomputes SfM once).
**Sources:** `otool -L` and `DYLD_PRINT_LIBRARIES` on `/opt/homebrew/Cellar/colmap/4.2.1_5/bin/colmap`; `RealColmapIdentityCheck`.

## 2026-12-22: Smaller fixes from the code review
**Status:** decided
- New Project is refused while a job runs, as Open was: the job kept running out of sight, could not be cancelled, and reopening its project put a second store on the folder.
- Project, frames, blur and imaging errors have descriptions; the app showed enum dumps such as `sourceExists(name: "IMG_2065.MOV")`.
- `EditorSession.exportPLY` fails with `exportNotStarted` when SuperSplat's export returns and no download starts within 10 s; nothing else ended the wait, and Save stayed disabled until a restart.
- Test videos are written with `appendImmediately` in a polling loop. The receiver's async `append` never returned in 2 of about 7 runs while Brush trained, hanging `swift test`, and a Swift Testing time limit could not stop it (the wait ignores cancellation). After the change, 15 of 15 runs passed during training. Source: [Apple forums, thread 813867](https://developer.apple.com/forums/thread/813867).
- The pruning loop of a training run no longer prunes once more when cancelled, and pruning skips exports another pass deleted: the two passes at the end of training raced, and the second to delete a file stopped early, leaving superseded exports behind.
- Removed: the progress parsing of COLMAP's exhaustive matcher and `ColmapDatabase.matchCount()`, unused since the GPU matcher took over matching.

## 2026-12-15: Depth supervision on IMG_2065 changes nothing measurable
**Status:** decided (experiment; nothing changed in the app)
**Context:** Pietro asked whether a LiDAR camera would give better splats. Depth maps help a trainer only if it has a depth loss: Brush has none on main (`d43bd1e`); PR #497 (open, conflicting) adds an L1 loss on inverse depth from float32 TIFFs in `depth/`, with the depth blending weights detached so it moves positions only. No Metal trainer has one (OpenSplat, msplat, MetalSplat lists it as out of scope); gsplat, DN-Splatter and LichtFeld Studio need CUDA. Before any LiDAR capture, the test was whether depth helps at all, with monocular depth standing in for LiDAR.
**Decision:** PR #497 merged by hand onto Brush main in `spike/tools/src/brush-depth` (local commit `f626ea1`, binary in `spike/tools/brush-depth-f626ea1`): the backward ported to the `bwd` module that #517 moved, the image loss fed the first 4 of the 5 rendered channels. Brush's tests pass, plus one added: a splat at distance 5 renders depth 5.000 and a farther target pulls it away. `spike/scripts/mono_depth.py` writes Depth Anything V2 Large maps (MPS, 627 s for 986 frames) aligned per image to the SfM points by scale and offset on inverse depth (graphdeco's `make_depth_scale.py`): median error on the sparse points 3.1%, p90 7%; the 7 maps above 15% (all on turns) and 3 frames with under 20 points have no map. Weight 0.07 is gsplat's `depth_lambda` 0.01 times its scene scale (1.1 × 6.34, the cameras' extent in model units); 0.7 is ten times that. Same settings as `refine1000` otherwise (`video/exp_2065_depth`):

| run | PSNR | SSIM | splats | far share | time |
|---|---|---|---|---|---|
| refine1000 | 25.66 | 0.9036 | 2,135,250 | 9.03% | 23 min |
| depth 0.07 | 25.63 | 0.9036 | 2,139,668 | 9.05% | 29 min |
| depth 0.7 | 25.69 | 0.9038 | 2,136,553 | 9.66% | 29 min |

"Far share" (`spike/scripts/floater_proxy.py`) is the share of splats with opacity above 0.5 farther than 10 SfM point spacings (0.10 units) from any SfM point; it does not read the depth maps. On the earlier runs it was 23.6% (base), 25.5% (opac), 21.8% (grow), so it tracks the floaters `refine1000` removed. Depth moved none of the measures beyond seed noise and costs 25% more time. Wider changes were not tried, because every measure was flat: a schedule decaying the weight as 3DGS does, a weight above 0.7. For this capture a LiDAR would help the poses (ARKit tracking through the turns), not the splats; better capture (walking the perimeter instead of turning in place) remains the cheaper fix. The proxy cannot see floaters in front of textureless walls, where SfM has no points; the exports are there for a look in the editor.
**Amended 2026-12-22:** the source tree and the binary were deleted; the merge is kept as `spike/tools/brush-depth-f626ea1.patch` (see "Abandoned tools and data deleted").
**Alternatives:** porting a depth loss into msplat (Metal code of our own, more work than the PR); the PR's `--estimate-metric-scale` (one global scale; unneeded with per-image alignment). Depth Anything V2 Large is CC-BY-NC 4.0 (Small is Apache 2.0): fine in `spike/`, a pending decision before the product.
**Sources:** https://github.com/ArthurBrussee/brush/pull/497; gsplat `examples/simple_trainer.py` (`depth_lambda`, `scene_scale`); graphdeco-inria/gaussian-splatting `utils/make_depth_scale.py`; https://huggingface.co/depth-anything/Depth-Anything-V2-Large-hf; `video/exp_2065_depth/{summary.txt,depth_fit.tsv,*/train.log}`.

## 2026-12-14: Brush parameters on IMG_2065 (1000 frames): refine every 1000 halves splats and time
**Status:** decided (experiment; app defaults unchanged)
**Context:** after the 1000-frame SfM of IMG_2065 joined the room into one model, Pietro asked to try other training parameters. The app run with defaults (all 986 images) ended with 4,520,117 splats, against 2,454,110 for the 154-image run of `video/camera`.
**Decision:** four brush-cli runs on `video/exp_2065_1000x4_exh/dataset`, 30k steps, seed 42, every 8th image held out (`video/exp_2065_variants`):

| run | change | PSNR | SSIM | splats | PLY | time |
|---|---|---|---|---|---|---|
| base | defaults | 25.69 | 0.908 | 4,547,780 | 1024 MB | 45 min |
| refine1000 | `--refine-every 1000` | 25.66 | 0.904 | 2,135,250 | 481 MB | 23 min |
| opac | `--opac-decay 0.008` | 25.65 | 0.907 | 3,806,766 | 857 MB | 41 min |
| grow | `--growth-grad-threshold 0.004` | 25.66 | 0.906 | 2,755,784 | 621 MB | 32 min |

PSNR differs by at most 0.04 dB, within the 0.025 dB that seeds 42 and 7 differed by in M0, so held-out quality is the same; `refine1000` gets it with half the splats in half the time. Brush's help says `refine-every` should be roughly the number of images needed to cover the scene, which the default 200 is far below for a 1000-frame room. Held-out views sit between training views, so PSNR says little about floaters seen from elsewhere; that needs a look in the editor. Not changed in the app until Pietro has looked: making `refine-every` follow the image count would change `Brush.Parameters` and the run records.
**Alternatives:** none dropped yet; combining `refine1000` with `grow` not tried.
**Sources:** `video/exp_2065_variants/*/train.log`, `summary.txt`; `brush-cli --help`.

## 2026-12-14: IMG_2065 split into 8 models; denser frames and exhaustive matching join it
**Status:** decided (experiment; defaults unchanged)
**Context:** Pietro's room capture IMG_2065 (270 s, 4K HEVC portrait, fast in-place turns) with 500 frames, 2 candidates and automatic (sequential) matching gave 8 COLMAP models; the largest, 154 of 501 frames (71-170 s), went to Brush, which trained only that part of the room (2.45 M splats, many floaters). The breaks fall on the turns: median blur score of the kept frames 40-75 at 80-100 s and 150-160 s against 350-500 elsewhere, consecutive-frame inliers down from ~1800 to 140-340, some consecutive pairs with no match. Hand-merging with `model_merger` + `bundle_adjuster` joined only models that share images (1+4: 219 images, 0.55 px; 2+5: 179 images, 0.58 px); the two halves have zero verified pairs between them, so nothing can align them (COLMAP needs at least 3 common registered images).
**Decision:** no change to the pipeline yet. `RealSfMCheck` takes `STUDIOCORE_SFM_TARGET_FRAMES` and `STUDIOCORE_SFM_CANDIDATES` so such runs can be repeated. With 1000 frames (3.7/s), 4 candidates and exhaustive matching: one model, 986 of 1001 images, 283,427 points, 0.67 px. The 15 missing frames are at 33 s, 86-89 s and 176 s, all on turns; the trajectory has no translation jump over 10x the median step except at 175.5 s (14x, across the missing frames). It is not cheap: 3 h 13 min end to end (extraction 2 min, GPU matching 55 min for 500k pairs at ~5600 SIFT features per image, verification 2 h 1 min, mapping 13 min, inside the 8-15 min estimated from drjohnson's 118 s scaled by observations). Exhaustive on 1000 frames cannot be the default; the next step is finding the cross-turn pairs cheaply (loop detection or vocab tree), and training on this model to see whether the floaters go.
**Alternatives:** merging the 8 models (only possible where they share images, see above); registering the trained splats directly (see `reports/Unire splat da sessioni diverse.md`: only CUDA code exists, and it needs overlap).
**Sources:** `video/camera` (Pietro's run), `video/merge_2065`, `video/exp_2065_1000x4_exh` and its log; COLMAP `alignment.cc` on `main`.

## 2026-12-10: What the Editor tab opens, saves and asks
**Status:** decided
**Context:** the Editor tab needed a list of files to open, a rule for unsaved edits, and a way to save that does not depend on SuperSplat's own menus.
**Decision:**

- The list shows the saved edits and, for each run that is not training, its newest export only: the intermediate exports serve the live preview, and a training run's export may be half written (Brush writes in place). Double-click opens one file; two selected compare as two layers (context menu, Compare).
- Save exports the single open layer through `window.editor.files.export` into a temporary folder on the project's volume, then `ProjectStore.saveEdit` moves it to `edits/`. The editor then counts as showing that edit, so the next save records an edit of an edit. Save is disabled while comparing, and refuses when the editor holds more or fewer than one layer (layers can be added or removed in SuperSplat's own panel).
- Unsaved edits: SuperSplat's dirty flag counts selections, and its `documentChanged` event fires when a layer is shown or hidden, so either would ask before every reload after a comparison. `EditorSession` listens to `documentChanged` and ignores the events where layer visibility changed; `markSaved()` clears the flag after a save. Undoing back to the saved state still counts as unsaved.
- Downloads started from SuperSplat's own menus (File, Export) open a save panel, and the file goes where the user picks, outside the project's records. At first they were cancelled so that Save would be the only way out; in use, confirming an export that then did nothing looked broken, and the menu offers formats Save does not (compressed PLY, SOG, `.splat`, an HTML viewer). Changed at Pietro's request on 2026-12-10. `EditorSession.chooseDestination` gets the suggested name and returns a destination or nil (cancel); `downloadEnded` reports failures, shown as an alert.
- The bundle copies the build as `Contents/Resources/dist`: Xcode names a copied folder reference after its path, not after the reference's name.
- DEBUG hooks for automated checks, like `-tab` and `-train`: `-editorOpen <run folder or edit id>[,<another>]` and `-editorSave YES`.

**Checked in the app** on `m3_app_2006`: the 30k run opens (432,628 splats) and is marked as open; two runs compare as two layers with Save disabled; saving the 7k run writes `edits/20261210-213954.ply` with the source's 317,184 splats, and saving that edit writes `edits/20261210-214116.ply` recorded as an edit of it. Five consecutive launches with `-editorOpen 20261210-205440 -editorSave YES` each saved a complete edit (same size, 317,184 splats), about 4 s per launch; those five test edits were then deleted. A list row inserted while the list showed kept the height of one line when its detail wrapped, so each detail is one line. Pietro checked the discard dialog, Open in Editor from a run's menu, and the save panel for SuperSplat's exports. `RealEditorCheck` checks that a download SuperSplat starts goes to the chosen destination, replacing a file there.
**Alternatives:** every kept export of every run (6 rows per 30k run); SuperSplat's `history.canUndo()` as the unsaved flag (counts selections); cancelling SuperSplat's own exports (the first choice, see above).

## 2026-12-10: The editor lives in a StudioEditor target and an Editor tab
**Status:** approved by Pietro
**Context:** M5 embeds SuperSplat v3.10.2 in a `WKWebView`, as validated by `spike/webview-host`. The code (scheme handler, the session that drives `window.editor`, export capture) needed a home, and the editor a place in the window.
**Decision:** a `StudioEditor` library target in the StudioCore package, like `StudioPreview`: byte ranges and path resolution are unit tests, and the three M5 "Verify" checks run against a real `WKWebView` in a suite enabled by environment variables. In the app, a third tab (Frames, Training, Editor); on the Editor tab the Sources and Pipeline panels are hidden so SuperSplat gets the window, and a run's context menu opens it there. The web view uses a non-persistent data store, as in the spike: SuperSplat keeps session state in web storage, and a leftover session can open dialogs that block a load. The SuperSplat build is bundled as built (`dist/`, 29 MB of which 18 MB are source maps, kept for the Web Inspector), referenced from `spike/tools/` like brush-cli.
**Measured:** `RealEditorCheck` on 2000 random splats of SH degree 3: SuperSplat writes the splats in another (spatial) order, so the round trip pairs them by exact position; then positions, scales, rotations and SH are bit-exact and opacity is within 1.1×10⁻⁵ in logit. Deleting the splats with opacity below 0.1 leaves exactly the others, and five fresh sessions in a row load and export. `EditorSession.open` does not wait for `viewport.ready()`: it waits for a frame, and WebKit draws none for a view it considers hidden. That hung the first run of the check; the cause was not the screen but the test process, which runs no `NSApp` event loop, so AppKit never learned that the window was visible. The frame-rate check takes AppKit's events while it waits. Taking all events instead made the test process exit (status 0, no crash report) when the pointer was over the window; not investigated further. On the trained IMG_2006 scene (432,628 splats, SH 3, `runs/20261210-191236/export_30000.ply`) in a 1280×800 window: loaded in 0.6-0.7 s, 58.9-60.8 fps orbiting in five runs (49.8 in the first, likely shader compilation), with a Teams call running. 60 fps is WebKit's `requestAnimationFrame` cap, so the real headroom is unknown; the synthetic 3M-splat scene of the spike ran at 30.
**Alternatives:** the code in the app target (the Verify checks only by hand); a separate editor window (more room, but window management per project).

## 2026-12-10: Edits are saved as edits/<id>.ply with a JSON record beside them
**Status:** approved by Pietro
**Context:** `PLAN.md` puts saved edits in `edits/<id>.ply`; the project needs to know what each edit came from.
**Decision:** `<id>` is the save time, `yyyyMMdd-HHmmss` (with `-2`, `-3`… within the same second, as run folders), and `edits/<id>.json` records the source (a run folder and export step, or another edit), the splat count and the date, like `run.json` for runs. As written (`EditRecord`, Swift's coding of the source enum): `{"savedAt": "<ISO 8601>", "source": {"run": {"folder": "20261210-205440", "step": 7000}}, "splatCount": 317184}`, or `"source": {"edit": {"id": "<id>"}}`. Moving the exported file to `edits/<id>.ply` claims the id: the move fails if the name is taken, and the next suffix is tried. The splat count comes from the PLY header; a file without one is refused and left in place.
**Alternatives:** the source in the file name only (`<run>_<step>_<n>.ply`): no new file, but the source of an edit of an edit gets lost or the names grow.

## 2026-12-10: A/B comparison loads both files when the editor page opens
**Status:** decided
**Context:** M5 compares two runs as two layers. SuperSplat's `window.editor.files.importUrl` accepts only `http:` and `https:` URLs (`editor-session.ts`), so a second file from the `studio://` scheme cannot be added to an open page.
**Decision:** comparing reloads the editor page with two `load` and `filename` query parameters; SuperSplat's `main.ts` imports every `load` parameter as a layer. A reload discards unsaved edits, so the app asks before comparing when there are any.
**Alternatives:** serving files over a local HTTP server (a listening socket for a single-user app, and a second origin); fetching the file in the page and simulating a drop (depends on SuperSplat's drop handler, not on its API).
**Sources:** SuperSplat v3.10.2 `src/main.ts` (`searchParams.getAll('load')`), `src/editor-session.ts` (`files.importUrl`).

## 2026-12-10: The preview sits in the Training tab, drawn on demand
**Status:** decided
**Context:** M4 step 4 puts the renderer in the app: the selected run (or the one training) with the sparse points and the SfM cameras.
**Decision:** the Training tab keeps the settings in its left column and gets the run list under them, with rows on three lines (date; steps and SH degree; scores or progress); the preview takes the whole right side. With the list beside the preview, as in M3, a `VSplitView` gave the preview a quarter of the height and ignored ideal heights. With no selection the preview follows the newest run, and Train clears the selection, so a new run shows as it trains. The preview shows the run's newest `export_<step>.ply`, checking for a newer one every 2 seconds while the run trains; loads are chained so snapshots change in order. Points and frusta come from `dataset/sparse/0`, the model Brush trains on (centered principal point, as `PreviewCamera` assumes); the view starts at the first SfM image, and buttons step through the images. The Metal view is paused and draws when the camera, the snapshot or a toggle changes, then twice more as sorts complete: the first sort to finish may have started before the change. A frame where MetalSplatter skipped the splats is not presented. Drag orbits around the scene's up, ⌥-drag or right-drag pans, scroll or pinch zooms. The `PreviewModel` lives in `ProjectModel`, created on first use, so switching tabs keeps the camera and the loaded snapshot.
**Alternatives:** continuous drawing at the display rate (keeps the GPU busy while Brush trains); a single settle frame (can leave a frame sorted for the previous viewpoint); file-system events instead of polling (Brush writes in place, so an event does not mean a complete file; the size check handles that either way, and 2 s polling of one folder costs nothing).

## 2026-12-10: Snapshots are size-checked before SplatIO parses them
**Status:** decided
**Context:** Brush writes `export_<step>.ply` in place (`tokio::fs::write` in `export_checkpoint`, `brush-process/src/train_stream.rs`), so the live preview can open a snapshot half written. A test with a truncated PLY never returned: in SplatIO at 464eb37, `SplatPLYSceneReader.read()` iterates PLYIO's element stream inside a `Task` with no `catch`, so PLYIO's `unexpectedEndOfFile` is dropped and the output stream is never finished; `readAll()` waits forever.
**Decision:** `Snapshot.load` reads the file into memory, computes the size its header announces (header length plus, per element, count × property widths; binary little-endian with fixed-size properties only, as Brush writes) and throws `SnapshotError.unexpectedSize` unless the file matches, before handing the bytes to `SplatPLYSceneReader(data)`. Parsing the bytes already read means the file cannot change under the parser. On a real export (IMG_2006, 272 413 splats, SH 3) the formula gives 64 291 084 bytes, the file's size. The snapshot tests have a one-minute limit, so a regression fails instead of hanging.
**Alternatives:** waiting for the file size to stop changing (a timing guess); loading only the export before the newest (the preview one interval late); patching MetalSplatter (a fork to maintain). Reporting the bug upstream is outward-facing and left to Pietro.
**Sources:** MetalSplatter 464eb37, `SplatIO/Sources/SplatPLYSceneReader.swift` (`read()`), `PLYIO/Sources/PLYReader.swift` (`processBinaryBody`).

## 2026-12-10: The preview draws points and cameras over the splats, with no depth buffer
**Status:** decided
**Context:** the offscreen renderer of M4 step 2 draws a snapshot with MetalSplatter, then the sparse points and the SfM camera frusta, and is checked against golden images.
**Decision:** the color target is `bgra8Unorm_srgb` (MetalSplatter converts the splat colors to linear and expects the target to encode them; the overlay shader converts COLMAP's sRGB colors the same way). There is no depth buffer: points and frusta are drawn over the splats, so they stay visible inside a dense splat cloud, and MetalSplatter takes its single-pass path. Frusta are as deep as a twentieth of the median distance from the cameras to the scene's median point. The overlay shader is compiled from source when the renderer starts (a few milliseconds): a `.metal` file in the package would need a resource bundle of its own, copied into the app like MetalSplatter's. Golden images are 128×128 PNGs next to the tests, recorded with `STUDIOCORE_RECORD_GOLDEN=1`; a render passes if at most 16 pixels (0.1%) differ by more than 8 levels in a channel. On this Mac renders are identical from run to run; the overlay alone covers 93 pixels, so 0.5% (81) would have let a missing frustum through.
**Alternatives:** depth-tested points (MetalSplatter's depth is the nearest splat's, so points would vanish behind faint splats); a precompiled shader library in the package's resources.
**Sources:** MetalSplatter at 464eb37, `SplatProcessing.metal` (`sRGBToLinear` on output) and `SampleApp/Scene/MetalKitSceneRenderer.swift` (`bgra8Unorm_srgb`).

## 2026-12-10: Brush exports every 1000 steps, intermediate snapshots are pruned
**Status:** approved by Pietro, provided training slows by at most ~10% (M4 "Verify")
**Context:** the live preview shows Brush's PLY snapshots. With one every 5000 steps it would change every ~3 min on IMG_2006; late snapshots are ~100 MB, so exporting more often and keeping everything would fill the disk (30 snapshots, ~2.5 GB per 30k run).
**Decision:** export every 1000 steps; once a newer snapshot exists, delete the previous one unless its step is a multiple of 5000 or the last one, so `runs/` keeps what it keeps today. `ProjectStore.train` prunes every 10 s while Brush runs and once more when it ends, whatever the outcome. The app takes the next run's settings from the newest run but resets the export interval to the default, since it sets the preview's cadence and not the training.
**Measured:** no measurable slowdown. Two 7k runs of IMG_2006 from the app (Debug build) with the live preview on the Training tab took 176 s and 173 s (`runs/20261210-230055`, `20261210-230401`), against 172-177 s for the M3 runs that exported every 5000 steps with no preview; PSNR 35.45 and 35.32 dB against 35.25 (`20261210-183050`). Pruning left `export_5000` and `export_7000` both times. The window was in front during the first run; during the second VS Code covered most of it, so snapshots were loaded but perhaps not drawn. A first attempt took 235 s (+34%) while a game under CrossOver used ~117% CPU and the GPU; that slowdown was spread evenly over the run, before the first export too, so it was the game.
**Alternatives:** every 5000 steps as in M3 (no change, a preview update every few minutes).

## 2026-12-10: The preview uses MetalSplatter at 464eb37, in a StudioPreview target
**Status:** approved by Pietro (MetalSplatter was chosen in M0; the target and the pin are new)
**Context:** M4 needs the live training preview, trained runs, the sparse cloud and the SfM cameras in a Metal view, and golden-image tests.
**Decision:** a `StudioPreview` library target in the StudioCore package, depending on StudioCore and on MetalSplatter pinned to commit 464eb37 (`main`, July 2026). The newest tag, 1.0.1 (February 2026), rejects PLYs with SH degree 1 or 2; 7c943ad (August) reads any degree and cd55a66 (September) validates the `f_rest_*` layout. MetalSplatter brings `spz-swift` (MIT, Niantic, pure Swift); `swift-argument-parser` is resolved but used only by its `SplatConverter` tool. MetalSplatter draws only splats, so the sparse points and the camera frusta get a small Metal pipeline of our own in the same command buffer. Each snapshot becomes a `SplatChunk`; a new one is added disabled and enabled after the next sort, which swaps snapshots without a blank frame. Brush exports in COLMAP's world frame (on IMG_2006 the splat centers and `points3D.bin` have the same median and spread), so points, cameras and splats overlay with no transform. Frames are drawn on demand (camera moved, snapshot arrived), not continuously, to leave the GPU to Brush.
**Alternatives:** a separate package (one more package to wire and test) or the app target (golden-image tests would need an app test target in the hand-written project).
**Sources:** [MetalSplatter](https://github.com/scier/MetalSplatter) (MIT) at 464eb37: `SplatRenderer` chunk API, `SampleApp/Scene/MetalKitSceneRenderer.swift`; [spz-swift](https://github.com/scier/spz-swift).

## 2026-12-10: A rerun of a saved run must score within 0.25 dB
**Status:** approved by Pietro (was P6: measure at 30k steps and set the tolerance from the spread)
**Context:** M3 asks that every run be reproducible from its saved config. `run.json` keeps every Brush argument (seed included), the trainer's hash and the dataset fingerprint, and a rerun applies them exactly, but Brush on Metal is not deterministic: identical runs give different splats (the final PLYs differ byte for byte). Three 7k-step runs of IMG_2006 with the same `run.json` settings (seed 42, every 8th image held out) scored 35.42, 35.11 and 35.25 dB, so the 0.1 dB first asked by `RealTrainingReproCheck`, taken from the 0.025 dB between two truck seeds in M0, failed.
**Decision:** the check runs at the default 30k steps: one run, then two more from the first one's `run.json`, all with the same settings, trainer and dataset, and a PSNR spread of at most 0.25 dB. Three 30k runs of IMG_2006 (`video/m3_app_2006`, 18 min each) scored 37.27, 37.23 and 37.34 dB, SSIM 0.9618-0.9620: a spread of 0.11 dB, standard deviation 0.06 dB. 0.25 dB is about twice that spread: three new runs exceed it in roughly 1-3% of cases, and it stays far below the differences that matter here (7k against 30k steps is 2 dB, exhaustive against sequential matching was 4.7 dB). The tolerance comes from the same three runs that pass it; an independent rerun of the check takes 55 min.
**Alternatives:** keeping 7k steps with 0.5 dB (three samples taken while Brush is still densifying); checking only that the settings, trainer and dataset are the same, without the score; making Brush deterministic, which means patching its GPU kernels.
**Sources:** `video/m3_repro_check.log` (7k), `video/m3_repro_check_30k.log` (30k), `run.json` of each run in `video/m3_app_2006/runs/`.

## 2026-12-10: Training in the app
**Status:** decided; the scoring switch approved by Pietro
**Context:** M3 asks for few exposed parameters (iterations, SH degree), live progress, cancellation and several runs per project. Without held-out views Brush reports no score, so runs could only be compared by eye.
**Decision:** a Frames | Training switch in the toolbar swaps the frame grid for the training view, in the window's large lower area, where the M4 preview will go. Settings: steps (5k, 10k, 15k, 30k, 50k), SH degree 0-3, and "Score held-out views", off by default (Brush trains on every image); on, every 8th image is held out as in M0 and the runs list shows PSNR and SSIM. The settings start as those of the newest run, seed included, so Train repeats it unless something is changed. The runs list shows status, start time, steps and SH degree, score, duration, the error of failed runs, a mark on runs trained on an older dataset, and Show in Finder. One job at a time per project: training disables the pipeline and import and the other way round (`ProjectStore` already refuses both at once); Cancel stops whichever runs. The debug build takes `-tab training` and `-train YES` for screenshots. brush-cli logs `Failed to parse merged config` when the export path has a space (`VSCode Projects`): it turns its options back into text and splits them on whitespace to merge them with a dataset's `args.txt`, and on failure keeps the command-line options (`merge_configs` in `brush-process/src/args_file.rs`). Our datasets have no `args.txt`, so the run gets exactly our arguments (a 30k run from the app trained 30k steps and exported into the run folder).
**Alternatives:** a third column next to Sources and Pipeline: about 240 pt wide at the minimum window size, too narrow for the settings and the runs. Seed and export interval stay hidden: they matter for reproducing a run, which `run.json` already covers.

## 2026-12-10: brush-cli is bundled in the app
**Status:** approved by Pietro
**Context:** the app has to start Brush. COLMAP is found in Homebrew's prefix, but brush-cli is built from source (`spike/tools/brush-main-d43bd1e/brush-cli`, 180 MB, outside git).
**Decision:** a Copy Files build phase ("Copy Trainer") copies it into `SplatStudio.app/Contents/MacOS/`; the app finds it with `Bundle.main.url(forAuxiliaryExecutable:)`. It is copied as is, without Code Sign On Copy: re-signing rewrote the binary (179.6 to 178.5 MB, new signature), so the trainer hash in `run.json` would differ between runs from the app and runs from the tests on the same Brush build. Its own ad-hoc linker signature is accepted as nested code: `codesign --verify --deep --strict` passes on a clean build. After an incremental build that re-copied brush-cli, the app's seal was stale (`nested code is modified`): build clean after changing the Brush build. The `.pbxproj` holds the pinned build's path, so changing the Brush build is an edit there, and building the app needs `spike/tools/` (a git worktree needs a link to the main checkout's). Started from the app, brush-cli runs in `/` with no `Cargo.toml` above it, and cubecl then keeps its autotune cache in `~/Library/Caches/cubecl` instead of `./target`.
**Alternatives:** a fixed folder outside the app (no build change, but a manual install step, and app and trainer can drift apart); a symlink in `/opt/homebrew/bin`, found like COLMAP (no code, but a foreign file in Homebrew's prefix).
**Sources:** Apple, [Placing content in a bundle](https://developer.apple.com/documentation/bundleresources/placing-content-in-a-bundle) and [Embedding a helper tool in a sandboxed app](https://developer.apple.com/documentation/xcode/embedding-a-helper-tool-in-a-sandboxed-app): helper tools go in `Contents/MacOS`, through a Copy Files phase to Executables with Code Sign On Copy; `CacheConfig::root` in `cubecl-environment` 0.12.0-pre.2.

## 2026-12-10: The mapper registers images with 10 inliers
**Status:** decided
**Context:** with P5's options (15 inliers, ratio 0.15), IMG_2006 split into 217-218 + 30-45 frames (87.4-87.9% of cameras within 5°/5%) on 10 of 16 geometric verifications of the same matches; P5 had been measured on a lucky draw. The split is at frames 61-78, where verified pairs have 15-60 inliers instead of hundreds, and `geometric_verifier`'s RANSAC is unseeded, so the inliers it keeps change per run. On a fixed database the mapper is deterministic (5 seeds, same result), and COLMAP's own sequential matching splits the same way: the GPU matcher is not the cause.
**Decision:** `--Mapper.abs_pose_min_num_inliers 10` and `--Mapper.abs_pose_min_inlier_ratio 0.1`, with `max_reg_trials` still 5; `SfMStep` version 5. On 8 fresh verifications of IMG_2006: one model of 246-247 frames every time, 98.0-99.2% within 5°/5% (the old options split 7 of 8). No change elsewhere: truck exhaustive and sequential 251/251, train exhaustive and sequential 301/301, drjohnson and playroom exhaustive 99.6%. Mapping takes 54-96 s on IMG_2006 against 53-61 s. End to end (`RealSfMCheck`, release, `video/m2_2006_inliers10`): one model, 247 of 250 images, 0.77 px, 127 s; 244 of 247 (98.8%) within 5°/5%.
**Alternatives:** triangulation angles at 1° (`tri_min_angle`, `filter_min_tri_angle`, default 1.5°): one model of 243 frames on 8 of 8, but drjohnson fell to 96.6%. Triangulating two-view tracks (`tri_ignore_two_view_tracks 0`, from COLMAP's FAQ): split a database that was whole. Merging the pieces with `model_merger`: failed. A fixed verification seed would make runs repeatable, not robust. Guided matching and DSP-SIFT with affine shape, Schönberger's advice for weak connectivity, change extraction and matching: not tried.
**Sources:** [COLMAP FAQ](https://colmap.github.io/faq.html) (two-view tracks, more matches), [COLMAP group: preventing a model from splitting](https://groups.google.com/g/colmap/c/9BnW1CTdsWo); mapper runs on the `video/seqgpu_2006` and `video/p5_2006` databases, re-verified, plus the projects `video/p5_truck`, `video/sfm_check_truck_seq`, `video/holdout_train_exhaustive`, `video/seqgpu_train_sequential` and `video/fix_*`.

## 2026-12-10: Sequential matching runs on the GPU matcher too
**Status:** decided (asked by Pietro)
**Context:** COLMAP matches on the GPU only with CUDA, so `sequential_matcher` ran its CPU brute force: 18 of the 20 minutes of the pipeline on train (301 images), ~150 s on IMG_2006.
**Decision:** `SfMStep` (version 4) generates COLMAP 4.2.1's sequential pairs itself (`sequentialPartners`, from `SequentialPairGenerator`) and matches them with `GPUMatcher.match(partners:)`, then runs `geometric_verifier`, as the exhaustive matcher already did; `sequential_matcher` is no longer called. With the default quadratic overlap COLMAP pairs each image, in name order, with the images 1, 2, 4… 2^(overlap-1) places later, not with the next `overlap` images as our documentation said. Name order is not image ID order (the extractor assigns IDs as threads finish), so pairs are generated by name, compared byte by byte as `std::string` does. On IMG_2006 the GPU reproduces all 492,637 matches of `sequential_matcher` (overlap 10) and the same 1,238 pairs with at least 15 matches, none extra, in 3.3 s. End to end (frames to undistorted dataset, `RealSfMCheck` alone in release, with the 10-inlier mapper): train sequential 116 s instead of ~20 min, 301 of 301 cameras within 5°/5%; IMG_2006 127 s instead of 238 s, 247 of 250 frames in one model, 98.8% within 5°/5%.
**Alternatives:** keeping COLMAP's CPU matcher for video (18 min on 301 images); exhaustive matching for video, now cheap on the GPU, but it folded IMG_2006 with the global mapper and is untested with the incremental one.
**Sources:** [COLMAP `pairing.cc` at 4.2.1](https://github.com/colmap/colmap/blob/4.2.1/src/colmap/controllers/pairing.cc) and `pairing.h` (defaults `overlap = 10`, `quadratic_overlap = true`); `RealGPUMatcherCheck` with `STUDIOCORE_MATCH_OVERLAP=10` on `video/p5_2006`.

## 2026-12-10: LoopMap stays out of the product for now
**Status:** approved by Pietro (was P3)
**Context:** [LoopMap](https://arxiv.org/abs/2612.10865) (Meta and CMU, 7 Dec 2026) estimates poses by looping the VGGT-Ω feedforward transformer until its tokens settle. It beats COLMAP and GLOMAP on pose accuracy across 23 datasets, most on hard view graphs and long sequences. For 3DGS on SMERF, though, COLMAP's cameras still train better (26.20 vs 25.62 dB PSNR). Plain PyTorch (no CUDA kernels, CPU documented, MPS not mentioned), 1B parameters (4.3 GB of weights), input at 512 px on the long side, 13 GB and 279 s for 500 frames on an H200 with offload. FAIR Noncommercial Research license, fine for a personal tool. Weights gated on Hugging Face. [Code](https://github.com/facebookresearch/loopmap), [weights](https://huggingface.co/facebook/loopmap).
**Spike (2026-12-10, `spike/scripts/loopmap_poses.py`, code `c9000a8`, weights SHA-256 `7ac34169…`):** LoopMap on the 250 IMG_2006 frames at 512×288 on MPS (M4 Pro, nothing else running), adaptive stopping after 5 passes, memory-efficient schedule. Poses written as a COLMAP dataset at full resolution (per-frame PINHOLE cameras, 100k points from its depth, the original frames), then Brush with the settings of the other runs.

| | COLMAP, incremental (product since P5) | LoopMap |
|---|---|---|
| Time for poses | 107 s mapping, ~4 min for the whole SfM step | 41 min (2458 s) |
| Memory | not measured (CPU, plus the GPU matcher for photos) | 31.6 GB peak footprint |
| Frames posed | 243 of 250 | 250 of 250 |
| Agreement with the global COLMAP model | median 0.09°, 98% within 5°/5% | median 0.96°, 1.6% of the radius; 96.4% within 5°/5% |
| Brush, held-out views | 37.00 dB, SSIM 0.963, worst 31.7 | 35.92 dB, SSIM 0.954, worst 32.0 |

Two COLMAP mappers agree with each other within 0.1°; LoopMap is ten times further from both. The PSNR gap mixes poses and images (COLMAP's dataset is undistorted, LoopMap's uses the original frames, and every 8th of 250 instead of 243 images is held out), but it is what each pipeline would deliver end to end. On H200 the authors report 279 s for 500 frames; here 250 frames take 41 min.
**Decision:** LoopMap does not enter the product: on this Mac it is 10-20× slower than COLMAP, needs 30 GB and a 4.6 GB model, and trains 1 dB worse on a capture COLMAP handles. Its strength, posing every frame without gross errors, matters only when COLMAP fails, and since the incremental mapper none of our captures does. It is revisited as a fallback if a capture fails; the spike environment and weights stay in `spike/tools/`.
**Amended 2026-12-22:** the environment and weights were deleted at Pietro's request (see "Abandoned tools and data deleted").
**Alternatives:** LoopMap as the default pose estimator (slower and less accurate here); as a fallback wired in now (a PyTorch runtime and a 4.6 GB model for a failure we have not seen); as an initializer for COLMAP (not tested).
**Sources:** [paper](https://arxiv.org/abs/2612.10865), [code](https://github.com/facebookresearch/loopmap); `spike/scripts/loopmap_poses.py`, project `video/loopmap_2006`.

## 2026-12-10: SfM uses COLMAP's incremental mapper with relaxed registration; M2 checks poses
**Status:** approved by Pietro (was P5; he left the choice to the agent); confirmed on three holdout scenes (end of the entry).
**Context:** M2's registration criterion passed while the geometry was wrong: the global mapper (GLOMAP, merged into COLMAP 4 as `global_mapper`) flipped 80-100 truck cameras by 180° (Brush 19.8-20.8 dB) and, under exhaustive matching, misplaced a block of ~95 IMG_2006 cameras (32.3 dB). All mapper variants were run on the same verified matches and compared with a reference model after a robust similarity alignment: the 3DGS authors' model for truck, our sequential global model (36.94 dB) for IMG_2006.

| Mapper | Truck, exhaustive | Truck, sequential | IMG_2006, sequential | IMG_2006, exhaustive |
|---|---|---|---|---|
| global | ~80 flipped | ~100 flipped | one model of 247 | ~95 misplaced |
| global after `view_graph_calibrator` | 73 flipped | right, 251 | split 200 + 28 + 11 | split 218 + 22, 19 wrong |
| incremental, defaults | right, 251 (26.06 dB) | not run | split 173 + 41 + 24 | split 217 + 28 |
| incremental, relaxed registration | right, 251 | right, 251 | one model of 243 | not run |

**Decision:** `SfMStep` (version 3) runs `mapper` with `--Mapper.abs_pose_min_num_inliers 15` (default 30), `--Mapper.abs_pose_min_inlier_ratio 0.15` (0.25) and `--Mapper.max_reg_trials 5` (3), for video and photos alike; matching stays automatic. Through the full pipeline: IMG_2006 243 of 250 frames in one model, Brush 37.00 dB (SSIM 0.963, worst view 31.7 dB) against 36.94 (0.960, 28.9) with the global mapper; truck 251 of 251, every camera right. Mapping takes about twice as long (107 s against 48 s on IMG_2006). M2's Verify gains a pose criterion, checked by `spike/scripts/pose_check.py`: at least 95% of the reference cameras within 5° and 5% of the scene radius. The tolerance was first proposed at 1° and 1%, but the IMG_2006 reference is itself an SfM estimate: the relaxed incremental model differs from it by at most 1.9° (90% within 1°/1%) while training slightly better, whereas real failures are 50-180° off. At 5°/5% the failures score 59-63% and the sound models 98-100%. The proposed Brush criterion (within 0.5 dB of M0 on truck) was dropped: truck trained on two near-identical models (63,326 vs 63,259 points, 0.570 vs 0.571 px, same focal) scored 26.06 and 27.43 dB, better on all 32 test views, because the undistorted images differ (977×544 vs 978×545 from the same frames). PSNR across datasets built differently measures the images, not the poses.
**Holdout:** three scenes not used for the choice, against the 3DGS authors' models as references, with the same pose criterion: train (Tanks and Temples, 301 frames), drjohnson (263 photos) and playroom (225 photos) from Deep Blending. The global mapper ran in the pipeline before this change, and the relaxed incremental mapper on the same verified matches.

| Scene, matching | Global | Incremental, relaxed |
|---|---|---|
| train, exhaustive (automatic: photos) | 63.1% | 100% |
| train, sequential | 100% | 100% |
| playroom, exhaustive (automatic) | 99.6% | 99.6% |
| drjohnson, exhaustive (automatic) | not measured: the GPU matcher failed | 99.6%, full pipeline after the fix (1cc9f6e) |
| playroom, sequential | 78.2% | 83.1% |
| drjohnson, sequential | 34.2% | 31.2%, split into 9 models |

The relaxed incremental mapper is never worse, and it is right wherever the automatic matcher would run. The last two rows pair unordered photos by name, which the automatic matcher never does. The run also found a GPU matcher bug: COLMAP's SIFT gives up to two descriptors per keypoint (15,061 on a drjohnson photo), so a single pair overflowed the 2^27-float block and matching failed; the block now grows to the largest pair. Projects `video/holdout_*`, `video/fix_*`.
**Alternatives:** keeping `global_mapper` (2× faster, wrong on symmetric scenes); `view_graph_calibrator` before it (fixes one case, splits video); the incremental defaults (split video into three models); later, if a capture still folds, Doppelgangers++ to drop false pairs or VidMap for video.
**Sources:** [GLOMAP](https://arxiv.org/html/2407.20219v2) and [FastMap](https://arxiv.org/pdf/2505.04612) on global SfM failing on symmetric scenes, [COLMAP FAQ](https://colmap.github.io/faq.html), [Doppelgangers++](https://arxiv.org/pdf/2412.05826), [VidMap](https://arxiv.org/pdf/2607.27194), [visloc-rs on registration thresholds](https://github.com/rsasaki0109/visloc-rs/pull/222); projects `video/p5_2006`, `video/p5_truck`, `video/sfm_check_*`.

## 2026-12-10: Training runs live in `runs/<date-time>/`, outside the step chain
**Status:** approved by Pietro (was P4)
**Context:** M3 asks for several runs per project, each reproducible from its saved config; the step chain has one output per step, replaced atomically.
**Decision:** option A of P4. Each run is a folder `runs/<yyyyMMdd-HHmmss>/` with `run.json` (status, times, error, Brush commit, every Brush argument including the seed, fingerprint of the `dataset/` it trained on), `train.log`, `export_<step>.ply` and its evaluation. Runs are found by listing `runs/`; `project.json` does not change. A run whose dataset fingerprint differs from the current one is shown as trained on an older dataset.
**Implementation:** `ProjectStore.train` and `runs()` (`Training/TrainingRun.swift`). Three details differ from the proposal or add to it. brush-cli reports only its crate version (`brush-cli 1.0.0`, the same across commits), so `run.json` keeps the SHA-256 of the executable instead of a commit. The dataset fingerprint hashes `dataset/sparse/0` (cameras, images, points3D) rather than reusing the step record, because COLMAP can return different poses for the same inputs. While a run trains, the pipeline is busy (`pipelineBusy`), so `dataset/` cannot change under Brush. A failed or cancelled run keeps its folder and its error; one left `running` by a crash becomes `failed` ("interrupted") on open, as steps do.
**Alternatives:** training as a fifth step (one run per project) or a fifth step with run subfolders (fights the step's atomic replace).

## 2026-12-10: Agents commit on local branches without asking
**Status:** approved by Pietro (was P2), no push and no merge
**Decision:** one commit per working, tested task, on local branches named as in `CLAUDE.md`. Never push, never merge into `main`.

## 2026-12-10: Automatic matcher: sequential for video, exhaustive only for photos
**Status:** decided
**Context:** with the GPU matcher, exhaustive matching became faster than sequential matching end to end on IMG_2006: 163 s against 238 s, same 247 of 250 images. Before making it the default, both outputs were trained with Brush (`main` d43bd1e, 30k steps, seed 42, every 8th image held out, the same 31 test views).
**Result:** sequential 36.94 dB PSNR (SSIM 0.960, worst view 28.9 dB); exhaustive 32.25 dB (SSIM 0.920, worst view 12.3 dB, 15 of 31 views worse by more than 1 dB). After a robust similarity alignment of the two models, 152 of 247 cameras agree (median 0.3°). In the exhaustive model the cameras of frames ~300-500 form a block misplaced by about 3 scene radii and rotated by 50°. That is a false loop closure: all-pairs matching links distant frames of a room that look alike, and the global mapper, less robust to outlier pairs than the incremental one, accepted them. The raw matches are COLMAP's own, so the GPU matcher is not the cause.
**Decision:** a new default `Matcher.automatic` (and the app's "Automatic"): sequential when any frame comes from a video, exhaustive (GPU) when all are photos, which have no sequence to follow. Truck (251 photos) registers 251 of 251 that way, but with 80-92 cameras flipped by the global mapper, whatever the matcher; the mapper question is P5 in `PENDING_DECISIONS.md`. Mixed projects match sequentially for now, so photos only match their neighbours by name. Exhaustive stays selectable.
**Alternatives:** exhaustive for everything (shown above to fold video reconstructions). Sequential with loop detection needs a vocabulary tree through faiss, which aborts with this COLMAP build. For mixed projects, our own pair list is possible later (sequential within each video, all pairs involving photos), since the GPU matcher writes the matches itself. No limit on the photo count yet: 251 photos took 110 s of GPU matching, and 1,000 would take about 30 min.
**Amended 2026-12-22:** the fold came from the global mapper. With the incremental mapper of P5, every pair of the same 250 frames gave 247 images and no fold in 3 runs, while the global mapper on those pairs folded again (see "Long videos: sequential pairs split IMG_2065…").
**Sources:** `video/sfm_check_2006` vs `video/sfm_check_2006_exh`, scores from `spike/scripts/eval_renders.py`; [COLMAP FAQ: the global mapper is less robust to matching outliers](https://colmap.github.io/faq.html); [exhaustive matching merging similar engine blades, fixed by sequential matching (TU Delft)](https://repository.tudelft.nl/file/File_7c3fa4a5-ab1d-46dc-97d3-88be0b16c1d5?preview=1); [Semantic Validation in SfM: sequential matching loses loop closures](https://arxiv.org/pdf/2304.02420).

## 2026-12-10: brush-cli runs under a pseudo-terminal
**Status:** decided
**Context:** M3 has to choose between running `brush-cli` as a subprocess with progress from its output and writing a small wrapper over `brush-c` (`PLAN.md`, "Integrating Brush"). brush-cli draws progress only with indicatif, which draws nothing when stdout is not a terminal; `RUST_LOG=info` adds log lines (dataset loaded, refine and eval results) but not per-step progress.
**Decision:** subprocess under a pseudo-terminal. `ToolRunner.run(terminal: true)` gives the tool an `openpty` terminal 200 columns wide; carriage returns end lines, escape sequences are removed, and the log keeps each line once per change. Checked on brush-cli d43bd1e (300 steps on truck): the bar redraws as `[0s] ○○○… 145/300 Steps (…)` every 5 steps, and the `INFO` lines come through. Cancellation stays the process group kill. `Brush.train` runs it with `RUST_LOG=info`, reads progress from the bar and scores from the `Eval iter` lines; a 300-step run on truck gives a progress update every few steps and a 28 KB log (runs of padding spaces collapsed: 97 KB before), so a 30k-step log is about 1.3 MB.
**Amended 2026-12-10:** the terminal also needs `TERM`. indicatif hides its bars when `TERM` is unset or `dumb` (`console::is_dumb`), and an app started from the Finder or `open` has no `TERM`: a 30k-step run started from the app trained, but its log had no `Steps` line and the UI stayed on "Loading dataset" for 17 minutes. In terminal mode `ToolRunner` now sets `TERM=xterm-256color` whatever the app inherited, since we own the terminal; the caller's `environment` can still override it. `RealBrushCheck` without `TERM` went from 1 progress update (failing) to 160, as with `TERM` set.
**Alternatives:** a wrapper over `brush-c` would bring Rust into the product, an important decision, for a progress callback that the terminal already gives; it also has no cancellation. Patching brush-cli to print plain lines means maintaining a fork. Progress from export files (`--export-every`) is coarse and costs a PLY write per update.
**Sources:** brush-cli `apps/brush-cli/src/lib.rs` at d43bd1e; vendored `console-0.16.4/src/term.rs` (`is_dumb`) and `indicatif-0.18.6/src/draw_target.rs` (`ProgressDrawTarget::term`); [Apple forums: Process with a pseudo-terminal, `openpty` vs `posix_openpt`](https://developer.apple.com/forums/thread/688534); [Swift Forums: Process with pseudo-terminal](https://forums.swift.org/t/swift-process-with-psuedo-terminal/51457).

## 2026-12-10: COLMAP gets SIGKILL 0.5 s after SIGTERM
**Status:** decided
**Context:** the M2 cancel check (cancel SfM during feature extraction on a copy of the IMG_2006 project, then rerun) passed: step `failed` with "cancelled", no COLMAP left running, no temporary folders, rerun registered 247 of 250. Cancelling took 5.5 s. COLMAP 4.2.1 takes the first SIGINT or SIGTERM as a request to stop at a safe point and save partial results (`util/cancellation.cc`, `doc/cli.rst`); `feature_extractor` was still running 8 s after SIGTERM, so `ToolRunner`'s 5 s grace period always ended in SIGKILL.
**Decision:** COLMAP steps pass a 0.5 s grace period. A cancelled step discards its output, so there is nothing for COLMAP to save. Rerun of the check: cancelling took 0.67 s, rerun 247 of 250.
**Alternatives:** a second SIGTERM, which COLMAP turns into `_Exit`: the same effect with a COLMAP-specific rule in the generic runner.

## 2026-12-10: Photos are grouped into COLMAP cameras by EXIF
**Status:** decided
**Context:** with one folder per source, every photo was its own folder, so `single_camera_per_folder` gave each photo its own intrinsics: 251 cameras for truck. Photo normalization also dropped all metadata, so COLMAP had no focal length prior.
**Decision:** the frames step keeps only Make, Model, FocalLength and FocalLenIn35mmFilm in normalized photos. GPS, times and orientation are dropped; the pixels are already upright. The SfM step puts photos in one folder per make, model, focal length and size, the key COLMAP's own EXIF grouping uses (`Bitmap::ExifCameraModel`). Photos without camera EXIF go in one folder per size. Video frames keep one folder per video. Checked by hand: COLMAP 4.2.1 reads the kept EXIF as a focal prior (`prior_focal_length = 1`). Frames step version 2 → 3, SfM step 1 → 2.
**Alternatives:** COLMAP's default grouping without per-folder cameras, which would need two extraction runs (videos per folder, photos by EXIF) because the option is global. A camera field in `frames.json` is a format change and would give COLMAP no focal prior. For photos without EXIF, one camera each is COLMAP's choice and is safe for mixed sources, but it leaves intrinsics unconstrained. Truck, run both ways (exhaustive matching, global mapper), compared with the 3DGS authors' model after a robust similarity alignment: on the cameras both runs place correctly, the median rotation error is 0.08° with one shared camera and 0.61° with one camera per photo. Both runs flip 80-92 cameras by 180°, a separate problem (see the matcher entries), so their Brush scores (19.8 and 20.8 dB) do not decide this. Cost: COLMAP 4.2.1 verifies pairs that share a camera without a focal prior with a shared-focal solver (`EstimateSharedFocalTwoViewGeometry`), which on truck's 26,235 exhaustive pairs took 3.5 min against 12 s for independent focals. Photos with EXIF focal take the calibrated path instead.
**Sources:** [COLMAP FAQ on shared intrinsics](https://colmap.github.io/faq.html), [COLMAP tutorial: a camera is a lens and zoom setting](https://colmap.readthedocs.io/en/latest/tutorial.html), [Semantic Validation in SfM](https://arxiv.org/pdf/2304.02420); COLMAP 4.2.1 `image_reader.cc` and `bitmap.cc`.

## 2026-12-10: GPU matcher on MPSMatrixMultiplication and a top-2 kernel
**Status:** superseded by "The GPU matcher runs one fused kernel"
**Context:** the M2 GPU matcher (`PLAN.md`, SfM under open decisions) ports `spike/scripts/gpu_match.py` to Metal. Options for the descriptor products: `MPSMatrixMultiplication`, MPSGraph, a fused kernel (product and running top-2 without writing the similarity matrix), Metal 4 tensor ops.
**Decision:** `MPSMatrixMultiplication` in float32 (exact for uint8 SIFT), computing both A·Bᵀ and B·Aᵀ so that both best-match searches read columns, which adjacent threads read at adjacent addresses. A Metal kernel then takes best and second best per column and applies COLMAP's thresholds; the shader is compiled with `mathMode = .safe` so `acos` at the thresholds agrees with COLMAP. Mutual check on the CPU. One image is matched against as many following images as fit two fixed 512 MiB buffers. That bounds memory, the prototype's lesson, and gives fixed shapes, so nothing recompiles. Pairs with fewer than 15 matches are dropped, as COLMAP does. SQLite through the system `SQLite3` module. `SfMStep`'s exhaustive matcher now runs it, writes the `matches` table and calls `colmap geometric_verifier`.
**Results:** on 100 IMG_2006 frames (4,950 pairs, 141k features), all 260,053 of COLMAP's CPU brute-force matches are reproduced, with none extra. Matching takes 2.4 s, against 52 s for COLMAP's CPU matching alone (21×) and 60 s with verification. Verifying the same raw matches takes 4 s. 2.25 of the 2.41 s are GPU time, so the CPU side does not matter. On the 250 frames, the whole pipeline takes 163 s instead of 238 s with sequential CPU matching: GPU matching and writing ~32 s, verification 37 s, mapping ~50 s. Both runs registered the same 247 images; this one has 35,272 points and 0.87 px, against 31,751 points and 0.78 px.
**Alternatives:** MPSGraph compiles a graph per shape, and it is reported faster than the native kernels mainly on large square products, while ours are N×128×M. A fused kernel would skip writing and reading the matrices, about a quarter of the GPU time here by bandwidth. It is the next step if matching ever dominates again; today verification and mapping do. Metal 4 tensor ops (`matmul2d`) are new, with no float32 numbers on M4.
**Sources:** [PyTorch issue: native Metal matmul vs MPSGraph](https://github.com/pytorch/pytorch/issues/198182), [Metal.jl: relaxed Float32 products](https://github.com/JuliaGPU/Metal.jl/pull/1197), [Strassen-Winograd on Apple Silicon (MPSMatrixMultiplication NT cost)](https://arxiv.org/pdf/2612.03052v1), [WWDC25: Metal 4 ML](https://developer.apple.com/videos/play/wwdc2025/262/). COLMAP 4.2.1 `FindBestMatchesOneWayBruteForce` for the rule.

## 2026-12-10: SfM matches video frames sequentially by default
**Status:** superseded by "Automatic matcher: sequential for video, exhaustive only for photos"
**Context:** M2 needs a default matcher that works on the CPU until the GPU matcher exists. Exhaustive brute force took 61 min for 248 frames in M0.
**Decision:** `sequential_matcher` with overlap 10 (COLMAP's default, quadratic overlap on), CPU brute force, then `global_mapper`. On the 250 frames selected from IMG_2006: extraction 28 s, matching 150 s, mapping 48 s; 247 of 250 images in one model, 31,751 points, 0.77 px. Exhaustive stays available as a parameter. Loop detection is off: it needs a vocabulary tree and goes through faiss, whose CPU matcher already aborts with this Homebrew build.
**Alternatives:** `vocab_tree_matcher` for unordered photos (same faiss problem, to test when photos matter); the GPU matcher of M2 for exhaustive matching.
**Sources:** `colmap sequential_matcher -h` (4.2.1); [ROMI COLMAP CLI notes](https://docs.romi-project.eu/plant_imager/developer/colmap_cli/); [COLMAP 4.2.0 global mapper returns every component](https://radiancefields.com/colmap-4.2.0-adds-multi-component-global-mapping-and-loma-learned-matching).

## 2026-12-10: One COLMAP camera per source
**Status:** decided
**Context:** a project can mix videos and photos, which do not share intrinsics.
**Decision:** the SfM step clones the selected frames into `colmap/images/<source>/` and extracts with `single_camera_per_folder`. To know each frame's source, the blur step now also writes the frame index entries of the selected frames to `blur/frames.json` (additive; blur version 1 → 2, so existing projects rescore once, ~2 s).
**Alternatives:** parsing the source from the frame name (fragile: photos keep their own names); reading `frames/frames.json` from the SfM step (breaks the rule that a step reads only its predecessor's output).

## 2026-12-10: External tools run through Foundation's Process
**Status:** decided
**Context:** COLMAP (and later the trainer) run as child processes that must be cancellable, with live progress.
**Decision:** `ToolRunner` on Foundation's `Process`. Checked on macOS 27: the child leads its own process group, so cancellation sends SIGTERM to the group and SIGKILL after 5 s. Output is read with `read(2)` on a Dispatch queue: `FileHandle.read(upToCount:)` waits for the full count (progress would arrive only at exit, caught by a test), and `FileHandle.bytes` does blocking reads on the Swift concurrency pool.
**Alternatives:** [swift-subprocess 1.0](https://github.com/swiftlang/swift-subprocess/releases/tag/1.0.1): built-in teardown on cancellation, but a new dependency for what 150 lines and six tests cover; reports of descendants surviving its teardown when the group leader exits.
**Sources:** [Swift Forums on FileHandle.bytes blocking](https://forums.swift.org/t/asyncthrowingstream-unexpectedly-hanging/81890), [Apple forums on pipes and EOF](https://developer.apple.com/forums/thread/690310).

## 2026-12-10: Steps report progress through an explicit parameter
**Status:** decided
**Context:** M2 needs progress from COLMAP's log in the UI (the progress API was deferred to M2 when the app was approved).
**Decision:** `PipelineStep.run` gets a `StepReporter` (stage name, fraction 0-1 or nil), and `ProjectStore.run` takes a closure receiving `StepProgress`. The app does not implement steps, so only StudioCore's own steps changed. Named `StepReporter` because Foundation on macOS 27 has its own `ProgressReporter` (the Swift-concurrency progress API), which is built around counts of units rather than named stages.
**Alternatives:** a task-local reporter (no signature change, but hidden state), Foundation's `ProgressManager`/`ProgressReporter`.

## 2026-12-10: COLMAP models read natively
**Status:** decided
**Context:** M2 diagnostics (registered images, models, reprojection error) and the M4 preview (points, cameras) need the sparse model.
**Decision:** `ColmapModel` reads `cameras.bin`, `images.bin` and `points3D.bin`, whose layout COLMAP 4.2.1 keeps from 3.x (rigs and frames live in separate files). Bounds-checked: a truncated file throws. On the IMG_2006 model it reports exactly what `model_analyzer` prints.
**Alternatives:** parsing `model_analyzer`'s output: enough for diagnostics, useless for the preview.
**Sources:** `src/colmap/scene/reconstruction_io_binary.cc` and `src/colmap/sensor/models.h` at tag 4.2.1.

## 2026-12-10: No Accessibility permission for automated UI checks
**Status:** decided (Pietro granted screen recording; he may still grant device control)
**Context:** driving the app with clicks needs the Accessibility permission, which macOS 27 folds into "Device Control and Data Access": mail, contacts, photos, keystrokes. Was P1 in `PENDING_DECISIONS.md`.
**Decision:** screen recording only. The debug build takes `-openProject <path>` and `-runThrough <step>` to reach the state to capture. `screencapture -l <window id>` fails on macOS 27 ("could not create image from window"), so captures use the window's bounds from `CGWindowListCopyWindowInfo` with `screencapture -x -o -R x,y,w,h`: only the app's rectangle, after bringing it to the front.
**Sources:** [Apple: Device Control and Data Access](https://developer.apple.com/news?id=oqng0zjk), [Help Net Security](https://www.helpnetsecurity.com/2026/11/17/apple-macos-app-permission-changes/).

## 2026-12-10: Captures and test projects ignored by git
**Status:** decided
**Context:** a test project created in `video/prova2/` (1 GB) showed ~750 frames as untracked files; only `*.MOV`, `*.mov` and `*.mp4` were ignored.
**Decision:** ignore the whole `video/` folder.
**Alternatives:** ignoring project subfolders by name (`frames/`, `blur/`…) would also hide future source folders with those names.

## 2026-12-10: Frame grid shows each group as one tile
**Status:** decided
**Context:** with one cell per frame, the two candidates of a group wrapped across rows, and the choice to review is always within a group (first test on IMG_2006).
**Decision:** the "All" view shows each group as a tile with its candidates side by side; "Kept" and "Discarded" stay per frame. Discarded frames at 55% opacity (30% hid the blur on the dark background). Thumbnails at 384 px, cache bounded at 512 MB rather than by count. Full size through a hover button and Quick Look, whose arrow keys flip between candidates in time order.
**Alternatives:** Spirula Studio's sharpness view (coloured squares, histograms with draggable thresholds) fits an absolute threshold, which we do not have.
**Sources:** [Spirula Studio PR #189](https://github.com/harry7557558/spirula-studio/pull/189).

## 2026-12-10: Sharpness shown relative to the group
**Status:** decided
**Context:** the Laplacian variance depends on content: on IMG_2006 a sharp frame of the white wall scores 10, so raw values compare only within a group.
**Decision:** each cell shows its score as a percentage of the sharpest candidate of its group; the raw score stays in the tooltip.

## 2026-12-10: A click inverts the automatic choice of one frame
**Status:** decided
**Context:** overriding a group's choice in the grid.
**Decision:** a click on a frame inverts the automatic choice for that frame only, a second click restores it. Swapping a pair takes two clicks; clicking only the discarded frame keeps both, which is also a valid choice (more frames).
**Alternatives:** a click that swaps within the group: one click per correction, but no way to keep both without another gesture.

## 2026-12-10: Xcode project written by hand
**Status:** decided
**Context:** the app needs an Xcode project created and built from the command line.
**Decision:** `App/SplatStudio.xcodeproj` written by hand in format 77 with one synchronized folder, so it rarely changes. `xcodebuild` creates the scheme on its own.
**Alternatives:** XcodeGen 2.49 (`syncedFolder`) or Tuist 4.62+ (buildable folders): a tool more to install for a file that changes almost never. XcodeGen stays the fallback if the project grows targets.
**Sources:** [XcodeGen](https://github.com/yonaskolb/XcodeGen), [Tuist buildable folders](https://tuist.dev/changelog/2025.08.11-buildable-folders).

## 2026-12-10: Blur keeps the sharpest of 2 sampled candidates
**Status:** decided
**Context:** the 2 candidates per window are sampled, not chosen among all source frames.
**Decision:** keep the sampling. On IMG_2006 the best of 2 reaches a median 95% of the sharpest frame of its window (all ~18 frames scored), below 80% in 12% of windows; scoring every frame raises the mean score by 8% but decodes 9× more frames.
**Alternatives:** dense choice per window, absolute rejection by edge width and near-duplicate removal by dHash (Spirula Studio): noted in `PLAN.md`, revisited if SfM or training shows the need.
**Sources:** [Reflct sharp-frames](https://github.com/reflct/sharp-frames-python), [Spirula Studio PR #189](https://github.com/harry7557558/spirula-studio/pull/189); measurement script `dense_vs_sparse.py` (not kept).
