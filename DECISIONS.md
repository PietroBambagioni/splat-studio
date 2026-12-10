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
**Alternatives:** LoopMap as the default pose estimator (slower and less accurate here); as a fallback wired in now (a PyTorch runtime and a 4.6 GB model for a failure we have not seen); as an initializer for COLMAP (not tested).
**Sources:** [paper](https://arxiv.org/abs/2612.10865), [code](https://github.com/facebookresearch/loopmap); `spike/scripts/loopmap_poses.py`, project `video/loopmap_2006`.

## 2026-12-10: SfM uses COLMAP's incremental mapper with relaxed registration; M2 checks poses
**Status:** approved by Pietro (was P5; he left the choice to the agent). The holdout scenes below are still running: if they contradict it, this entry is revisited.
**Context:** M2's registration criterion passed while the geometry was wrong: the global mapper (GLOMAP, merged into COLMAP 4 as `global_mapper`) flipped 80-100 truck cameras by 180° (Brush 19.8-20.8 dB) and, under exhaustive matching, misplaced a block of ~95 IMG_2006 cameras (32.3 dB). All mapper variants were run on the same verified matches and compared with a reference model after a robust similarity alignment: the 3DGS authors' model for truck, our sequential global model (36.94 dB) for IMG_2006.

| Mapper | Truck, exhaustive | Truck, sequential | IMG_2006, sequential | IMG_2006, exhaustive |
|---|---|---|---|---|
| global | ~80 flipped | ~100 flipped | one model of 247 | ~95 misplaced |
| global after `view_graph_calibrator` | 73 flipped | right, 251 | split 200 + 28 + 11 | split 218 + 22, 19 wrong |
| incremental, defaults | right, 251 (26.06 dB) | not run | split 173 + 41 + 24 | split 217 + 28 |
| incremental, relaxed registration | right, 251 | right, 251 | one model of 243 | not run |

**Decision:** `SfMStep` (version 3) runs `mapper` with `--Mapper.abs_pose_min_num_inliers 15` (default 30), `--Mapper.abs_pose_min_inlier_ratio 0.15` (0.25) and `--Mapper.max_reg_trials 5` (3), for video and photos alike; matching stays automatic. Through the full pipeline: IMG_2006 243 of 250 frames in one model, Brush 37.00 dB (SSIM 0.963, worst view 31.7 dB) against 36.94 (0.960, 28.9) with the global mapper; truck 251 of 251, every camera right. Mapping takes about twice as long (107 s against 48 s on IMG_2006). M2's Verify gains a pose criterion, checked by `spike/scripts/pose_check.py`: at least 95% of the reference cameras within 5° and 5% of the scene radius. The tolerance was first proposed at 1° and 1%, but the IMG_2006 reference is itself an SfM estimate: the relaxed incremental model differs from it by at most 1.9° (90% within 1°/1%) while training slightly better, whereas real failures are 50-180° off. At 5°/5% the failures score 59-63% and the sound models 98-100%. The proposed Brush criterion (within 0.5 dB of M0 on truck) was dropped: truck trained on two near-identical models (63,326 vs 63,259 points, 0.570 vs 0.571 px, same focal) scored 26.06 and 27.43 dB, better on all 32 test views, because the undistorted images differ (977×544 vs 978×545 from the same frames). PSNR across datasets built differently measures the images, not the poses.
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
**Sources:** `video/sfm_check_2006` vs `video/sfm_check_2006_exh`, scores from `spike/scripts/eval_renders.py`; [COLMAP FAQ: the global mapper is less robust to matching outliers](https://colmap.github.io/faq.html); [exhaustive matching merging similar engine blades, fixed by sequential matching (TU Delft)](https://repository.tudelft.nl/file/File_7c3fa4a5-ab1d-46dc-97d3-88be0b16c1d5?preview=1); [Semantic Validation in SfM: sequential matching loses loop closures](https://arxiv.org/pdf/2304.02420).

## 2026-12-10: brush-cli runs under a pseudo-terminal
**Status:** decided
**Context:** M3 has to choose between running `brush-cli` as a subprocess with progress from its output and writing a small wrapper over `brush-c` (`PLAN.md`, "Integrating Brush"). brush-cli draws progress only with indicatif, which draws nothing when stdout is not a terminal; `RUST_LOG=info` adds log lines (dataset loaded, refine and eval results) but not per-step progress.
**Decision:** subprocess under a pseudo-terminal. `ToolRunner.run(terminal: true)` gives the tool an `openpty` terminal 200 columns wide; carriage returns end lines, escape sequences are removed, and the log keeps each line once per change. Checked on brush-cli d43bd1e (300 steps on truck): the bar redraws as `[0s] ○○○… 145/300 Steps (…)` every 5 steps, and the `INFO` lines come through. Cancellation stays the process group kill. `Brush.train` runs it with `RUST_LOG=info`, reads progress from the bar and scores from the `Eval iter` lines; a 300-step run on truck gives a progress update every few steps and a 28 KB log (runs of padding spaces collapsed: 97 KB before), so a 30k-step log is about 1.3 MB.
**Alternatives:** a wrapper over `brush-c` would bring Rust into the product, an important decision, for a progress callback that the terminal already gives; it also has no cancellation. Patching brush-cli to print plain lines means maintaining a fork. Progress from export files (`--export-every`) is coarse and costs a PLY write per update.
**Sources:** brush-cli `apps/brush-cli/src/lib.rs` at d43bd1e; [Apple forums: Process with a pseudo-terminal, `openpty` vs `posix_openpt`](https://developer.apple.com/forums/thread/688534); [Swift Forums: Process with pseudo-terminal](https://forums.swift.org/t/swift-process-with-psuedo-terminal/51457).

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
**Status:** decided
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
