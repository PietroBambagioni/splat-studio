# Splat Studio: development plan

Native macOS app for creating, viewing and editing 3D Gaussian splats from iPhone and drone (DJI Neo 2) captures. Personal tool: single user, runs locally on an Apple Silicon Mac (M4 Pro, 48 GB).

## Scope

**v1:**

- Guided pipeline: import video/photos, frame extraction, blur filtering, SfM with COLMAP, undistortion, training with live progress.
- Live preview of training and of the SfM result (sparse cloud, cameras) in a native Metal view.
- Viewer and editor: SuperSplat embedded in a `WKWebView` (selection, deletion, crop, transforms, undo/redo), with results saved back into the project.

**Out of scope for v1:** sharing, cloud/multi-user, mesh extraction, semantic selection (SAM), iOS capture app, distribution to other Macs. Compressed formats (`.spz`, SOG) and the HTML viewer come with SuperSplat's own export and need no studio-specific work.

## Environment

Verified on 2026-12-09:

| Component | Version | Notes |
|---|---|---|
| macOS | 27.0.1 | |
| Xcode | 27.2 (`/Applications/Xcode.app`) | Metal Toolchain 27B47 installed separately |
| Swift | 6.4.2 | |
| COLMAP | 4.2.1, our build (`tools/colmap/build.sh`) | In the app with every library it needs, and a changed Ceres 2.2.0 inside. CPU only (GPU code is CUDA-only, no Metal backend). Homebrew's 4.2.1_5 (pinned with `brew pin colmap`) stays for measurements; its faiss-based CPU matcher aborts with faiss 1.16.1, use `--SiftMatching.cpu_brute_force_matcher 1` |
| libjpeg-turbo | 3.2.1 (IJG, BSD, zlib) | Static library frozen in `StudioCore/Vendor/`; decodes JPEG for the Metal SIFT to COLMAP's pixels |
| Rust | 1.99.1 (Homebrew) | builds Brush `main` (`cargo build --release --locked -p brush-cli`, 3 min) |
| Node | 26.5.0 (Homebrew) | builds SuperSplat (requires ≥ 20.19) |
| SuperSplat | v3.10.2 (MIT) | built from the release tag by `tools/supersplat/install.sh` |

`xcode-select` points to `/Applications/Xcode.app/Contents/Developer` (set on 2026-12-09).

### Development workflow

- Code is written in VS Code with the official Swift extension (SourceKit-LSP, LLDB).
- `StudioCore` is a SwiftPM package: `swift build` / `swift test` from the terminal, no Xcode needed.
- The app target lives in `App/SplatStudio.xcodeproj`, written once by hand (format 77, one synchronized folder `App/SplatStudio/`, local package `../StudioCore`), so files added from VS Code are picked up without editing the `.pbxproj`. Build with `xcodebuild -project App/SplatStudio.xcodeproj -scheme SplatStudio -derivedDataPath App/.build build`; the app is `App/.build/Build/Products/Debug/SplatStudio.app`. If the project file ever needs regenerating, XcodeGen ≥ 2.49 supports synchronized folders (`syncedFolder`).
- Xcode is opened only for the Metal debugger (GPU frame capture) and Instruments. Captures can also be saved from code with `MTLCaptureManager` and opened later.

### Signing and sandbox

- Local builds use the automatic ad-hoc signature. No paid developer account, no notarization.
- Ad-hoc signatures change on every build, so macOS may re-ask for access to protected folders (Desktop, Documents, Downloads). If that becomes annoying, sign with the free Personal Team certificate. Files picked through the open panel are not affected.
- App Sandbox is off, so the app can launch COLMAP and Brush on any folder.
- Deployment target: macOS 27. No backward compatibility needed for a personal tool.

## Architecture

Four components:

- **StudioCore** (SwiftPM package, no UI): project model and pipeline state machine, COLMAP process runner and output parsers, COLMAP model reader, PLY reader/writer, frame extraction (AVFoundation, HDR to SDR), blur scoring (MPS/Accelerate).
- **Preview** (Metal, MetalSplatter as-is): live training preview, sparse point cloud, camera frusta. Read-only, so no fork is needed.
- **Editor** (SuperSplat in a `WKWebView`): viewing and editing of trained splats. See "Viewer and editor" under decisions.
- **App** (SwiftUI): project list, pipeline view with per-step status and logs, preview, editor host.

External dependencies:

- **COLMAP** 4.2.1, run as a subprocess, for SfM and undistortion. Our own build, frozen in the app with its libraries.
- **Trainers**: our own, in `Trainer/` (the recipe of InstantGS on Metal), and Brush `main` pinned at commit d43bd1e with the changes of `spike/brush`, built from source. Both in the app since 2026-12-23; until then only Brush, unchanged (decided in M0).
- **SuperSplat** v3.10.2 (MIT), built from the tag and bundled in the app.
- **libjpeg-turbo** 3.2.1, a static library in `StudioCore/Vendor/`, for the Metal SIFT.
- **MetalSplatter** (MIT) for the preview, pinned to a commit. The latest tag (1.0.1, Feb 2026) rejects PLY files with SH degree below 3; the fix was merged in Sep 2026.

### Project layout on disk

Each scene is a folder:

```
MyScene/
  project.json     # sources, steps, parameters, status, input fingerprints
  source/          # imported videos/photos (copies; APFS clones on the same volume)
  frames/          # extracted frames
  blur/            # blur scores and the selected frames
  colmap/          # database.db, sparse/0
  dataset/         # undistorted images + sparse/0 (PINHOLE), trainer input
  runs/<id>/       # config, log, checkpoints, final .ply, metrics
  edits/<id>.ply
```

### Pipeline state

Implemented in `StudioCore/` (`ProjectStore`), with unit tests.

- Each step reads the previous step's output, writes into a temporary directory and, on success, swaps it with its output directory in one atomic rename (`renamex_np` with `RENAME_SWAP`). On failure or cancellation the step is `failed`, the partial output is deleted and the previous output stays.
- A step's fingerprint is the SHA-256 of its id, implementation version, parameters, the upstream fingerprint and, for the steps that run COLMAP, its version and build hash. Same fingerprint, status `done` and output directory present: the step is skipped.
- Starting a step removes the records of every step after it. Fingerprints alone would miss a rerun with unchanged inputs but a different output (COLMAP's RANSAC is not deterministic).
- The chain starts from the sources' fingerprint. Each source is hashed (SHA-256) at import; later runs compare size and modification time and hash again only if one of them changed, so a copy that only touches the date invalidates nothing.
- A step found in `running` state when a project is opened (crash, force quit) is marked `failed` and rerun from scratch; leftover temporary directories are deleted.

### Pipeline steps

1. **Ingest:** copy source videos/photos into `source/`. This is the import action, not a pipeline step: its result is the sources' fingerprint.
2. **Frames:** extract frames with AVFoundation at a configurable rate or target count, converting HLG/Dolby Vision to SDR.
3. **Blur filter:** variance of the Laplacian per frame, keep the sharpest candidate of each group of `candidatesPerFrame` (the "batched" method of Reflct's sharp-frames), manual override in a frame grid. Later, if SfM or training shows the need: choosing among all source frames of a window instead of 2 sampled candidates (on IMG_2006 the 2 candidates reach a median 95% of the window's sharpest frame, below 80% in 12% of windows; dense choice +8% mean score, but every frame must be decoded), rejecting windows that are blurred throughout with an absolute measure (edge width in pixels, as Spirula Studio does), and skipping near-duplicates when the camera stands still (difference hash).
4. **SfM:** SIFT features on the GPU, the same as COLMAP's (`SIFTExtractor`), then matching, then the incremental `mapper` with relaxed registration (10 inliers, ratio 0.1, 5 trials) and a lighter global bundle adjustment (redundant points left out, run after the model grows by 30%). `global_mapper` (GLOMAP) was the first choice, faster and one model per video, but it flipped truck cameras and folded IMG_2006 under exhaustive matching; the incremental defaults split video into several models (see `DECISIONS.md`). Matching is the bottleneck on CPU: on the 248-frame iPhone spike, extraction took ~30 s while exhaustive brute-force matching (~30.6k pairs, including geometric verification) took 61 min on 14 cores. Defaults: for video frames the sequential pairs plus the loop pairs a preemptive pass finds (the 512 largest-scale features of every pair, 8 matches or more), exhaustive for photos, all matched by the GPU matcher and verified by our own Metal verifier (`METAL_MATCHING.md`); COLMAP's own matchers and `geometric_verifier` are not used.
5. **Undistort:** `image_undistorter` with `--output_type COLMAP`, then move `sparse/*.bin` into `sparse/0`. Cameras are estimated as `SIMPLE_RADIAL` for the iPhone, whose lens distortion is already corrected in camera (`OPENCV` overfits: fx and fy diverged by 5% on the first capture); the model for the Neo 2 is decided on its own capture. The trainer always gets `PINHOLE` input. This matters most for the Neo 2 (119.8° FOV).
6. **Train:** chosen trainer on `dataset/`, one folder per run.

## Open decisions (settled in M0)

**Trainer.**

- *msplat*: Metal-only training with a Swift package and C API bridge. In-process, so live preview and cancellation are straightforward. Young project, single author.
- *Brush*: more widely used, runs as a subprocess. CLI output must be parsed, preview only through exported `.ply` snapshots, self-described as not production ready.
- Preference: msplat, if it passes the quality bar. Brush is the fallback.
- Acceptance criterion: PSNR on held-out views (every 8th image) at most ~0.5 dB below Brush on the same input. Then compare training time and peak memory.
- *M0 result (2026-12-09)*, Tanks and Temples "truck" from the 3DGS authors (251 images at 979×546, the resolution of the paper), 30k steps, defaults, test views every 8th image by filename (the same split in both trainers, checked in their source), every render scored by `spike/scripts/eval_renders.py`:

  | Trainer | PSNR | SSIM | Gaussians | Time (AC power) | Peak memory |
  |---|---|---|---|---|---|
  | msplat 1.1.4 (4 runs) | 25.36 dB (25.32-25.43) | 0.877 | 1.85 M | 9.3 min | 17-18 GB |
  | Brush v0.3.0 (2 seeds) | 26.09 dB (26.08-26.10) | 0.895 | 1.63 M | 26 min | 4.3-5.2 GB |
  | Brush `main` d43bd1e (2 seeds) | 26.19 dB (26.18-26.20) | 0.897 | 1.59 M | 25-29 min | 6.1-6.2 GB |

  msplat matches the original 3DGS (independent reruns on truck: 25.25-25.41 dB) and is 2.7× faster, but it fails the criterion: 0.83 dB below Brush `main`, with three times the memory. **Decided (2026-12-09): Brush `main` pinned at d43bd1e.** Times were measured on AC power only: on battery, and with the lid closed, msplat took 21-37 min for the same run.
- *Integrating Brush.* `brush-cli` (headless, added after v0.3.0) prints no progress when its output is not a terminal. `brush-c` offers a blocking `train_and_save` with a per-step progress callback but no cancellation. Live preview in both cases goes through `.ply` exports every N steps (`--export-every`). Settle in M3: subprocess with progress from logs, or a small wrapper over `brush-c` that prints progress and is cancelled by killing it.
- A custom trainer was excluded until 2026-12-23, as a project of its own. The experiment on InstantGS wrote one, and Pietro decided to put it in the app next to a faster Brush: it trains a long video in 1 to 5 minutes with a better score than Brush's 23 to 45 minutes (see `DECISIONS.md`).

**Viewer and editor: SuperSplat in a `WKWebView` (decided 2026-12-09).** Alternatives were SuperSplat as an external browser tool, and a native Metal viewer/editor built on MetalSplatter. Embedding removes the native editor (the largest and riskiest part of the plan, including SH rotation when baking transforms) and brings 8 selection tools, transforms and every export format.

- *Integration* (validated in M0 by a prototype, `spike/webview-host/`, in git until 2026-12-28): a `WKURLSchemeHandler` serves the SuperSplat build and the project files under one origin (`studio://app/…` and `studio://app/project/…`): a second host would be cross-origin and WebKit blocks the fetch. The handler must support single `Range` requests and identify tasks with a per-request token, because SuperSplat probes with an aborted `Range: bytes=0-0` request and a new task can reuse the freed task's address. Files open through `?load=<url>&filename=<name>`; the app drives the editor through `window.editor` (layers, selection, history, viewport, `files.export`); exports arrive as downloads, captured with `WKDownloadDelegate` into the project. No fork of SuperSplat is needed. Use a non-persistent website data store unless SuperSplat preferences should survive restarts.
- *Spike results* (3M-gaussian synthetic PLY, 710 MiB, SH degree 3, window 1512×872 pt at 2× scale, three consecutive runs): WebGPU available in the `WKWebView` (secure context, Apple adapter). Load in 2.9-3.0 s. 30 fps while orbiting at 3024×1744 px. Selecting splats with opacity < 0.1 (408,956) and deleting them, then exporting, gives a PLY of 2,591,044 gaussians, bit-exact on positions, SH, scales and rotations in the original coordinate frame (the 180° display rotation is not baked). Normals are dropped and opacity differs by at most 4×10⁻⁴ in logit.
- *Open point:* 30 fps on a synthetic scene with heavy overlap is usable for editing but below the 60 fps a native renderer would target. Measure again on a real trained scene in M5. *Closed 2026-12-10:* the trained IMG_2006 scene (432,628 splats) orbits at 59-61 fps, WebKit's cap.

**SfM.** COLMAP. RealityKit's `PhotogrammetrySession` returns poses and a sparse point cloud natively, but does not reliably expose camera intrinsics, so it is not enough for 3DGS.

- *GPU matcher.* The app does feature matching itself instead of relying on COLMAP's CPU path: read SIFT descriptors from `database.db`, brute-force match on the GPU (descriptor matrix product, ratio test, mutual check), write the raw matches straight into the `matches` table and run `colmap geometric_verifier` (multi-threaded). `matches_importer` is not used: it loads text match lists on a single thread (577 s for 1.9M matches). Metal/MPSGraph in the app, PyTorch MPS for prototyping.
  - *Prototype* (`spike/scripts/gpu_match.py`, PyTorch MPS): matches identical to COLMAP's CPU brute force on all 7,544 matched pairs of the iPhone spike (1,860,530 matches). Matching 122 s plus verification 60-110 s, against 61 min on CPU. With identical raw matches, the mapper produced one model of 199 images on the GPU run and three models (171 + 31 + 10) on the CPU run: RANSAC draws in verification differ slightly (3,532 vs 3,522 verified pairs), and incremental SfM on this capture is unstable enough for that to change the outcome.
  - *Lessons for the Metal version.* The dot products of uint8 descriptors are exact in fp32. The GPU queue must be bounded: queuing a whole row of pairs allocated their distance matrices at once (14 GiB for 40 large pairs) and pushed the machine into swap. Top-2 via two max reductions instead of `topk`, which is ~10× slower on MPS. Pairs with fewer than 15 matches are dropped, as COLMAP does. On MPS, varying tensor shapes recompile kernels; padding descriptor counts to multiples of 512 cut the run from 406 s to 142 s. A fused Metal kernel (matrix product + running top-2) would avoid materializing the distance matrix entirely.
- *Porting COLMAP's CUDA code to Metal: rejected in M0, reopened on 2026-12-22.* In M0 extraction took ~30 s on CPU and matching alone was the bottleneck, which the GPU matcher solved with far less code. On 1000 frames extraction takes 2.3-2.9 min and global bundle adjustment 3.3 min, so both are planned on Metal (`METAL_PORT.md`, M2 follow-up). SIFT is a port of COLMAP's CPU path, not of SiftGPU.
- *Learned features* (ALIKED or SuperPoint + LightGlue on MPS) are a fallback if SIFT fails on low-texture scenes such as white walls. Not in v1 unless needed: they add PyTorch as a dependency.

**Reference datasets.** Tanks and Temples "truck" (preprocessed by the 3DGS authors; used for the trainer comparison) and the second iPhone capture (`video/IMG_2006.MOV`, 75.7 s, 4K60 SDR, filmed walking around a room): `global_mapper` registered 225 of 227 frames, focal 1599 px (≈1570 expected for the iPhone 13 main camera at 1080×1920), k1 0.03, reprojection error 0.91 px; trainer input in `spike/data/iphone_2006/dataset/`. A Neo 2 capture is still pending. `video/IMG_2007.MOV` (7 s, HLG BT.2020 10-bit, Dolby Vision profile 8) is the HDR test clip for M1.

## Milestones

Estimates assume full-time work.

### M0: setup and spike (~1 week)

- Toolchain ready (done).
- Two reference datasets. The first iPhone capture (`IMG_1992.MOV`, a room filmed mostly by rotating in place) does not constrain the focal length: COLMAP converged to implausible intrinsics with both `OPENCV` (fx ≠ fy by 5%) and `SIMPLE_RADIAL` (f ≈ 3160 px, about twice the expected value). Re-captured walking around the room (`IMG_2006.MOV`): intrinsics now plausible, see Reference datasets. Done for the iPhone; Neo 2 pending.
- Train msplat and Brush on the same undistorted input (done on truck, see Trainer under decisions).
- SuperSplat in `WKWebView`: done, see "Viewer and editor" under decisions.

**Verify:** a table with PSNR, training time and peak memory for both trainers, and the decisions taken from those numbers.

### M1: project model and ingest (1-2 weeks)

- Manifest and pipeline state machine (done, `StudioCore/`).
- Import of videos and photos (done: copy and hashing in `ProjectStore.importSource`; in the app, the Import… file picker and drag and drop onto the project window).
- Frame extraction with configurable rate or count, HDR to SDR (done, `FramesStep`: uniform candidates through a video composition; IMG_2006 gives 500 candidates in 11 s). HLG (iPhone HDR, also Dolby Vision 8.4) is read as the HLG signal and converted by `HLGToSDR`, a static display-light conversion after BT.2100/BT.2408-9: OOTF at 1000 cd/m², OOTF adjustment 1/1.15, reference white at 90% SDR, exponential highlight shoulder, BT.1886. AVFoundation's own conversion (reference white at ~60% SDR, identical with the Dolby Vision RPU stripped) cost SIFT 26% of its keypoints on IMG_2007. IMG_2007: 424 4K candidates in 29 s; mean error against the numpy reference 1.3/255 (`spike/scripts/check_hlg_tonemap.py`). PQ is left to AVFoundation.
- Blur scoring (done, `BlurStep`: Laplacian variance, sharpest candidate per group, manual overrides; 500 frames in 1.7 s) and frame grid to review/override discards (done, app: one window, recent projects, sources, pipeline with frame parameters, grid with sharpness relative to the group, click to invert the automatic choice, Quick Look, Apply reruns blur only).

**Verify:**

- Unit tests for the state machine: skip, invalidation, recovery after crash.
- An HLG iPhone video produces SDR frames with correct colors (compared against a reference frame).
- Reviewing the IMG_2006 groups in the frame grid, the automatic choice is corrected in fewer than 5% of the groups. Passed 2026-12-10: Pietro reviewed the 250 groups (copy `video/m1_review_2006`) and corrected none. M1 accepted.

### M2: SfM (2-3 weeks)

- COLMAP runner: feature extraction, matcher chosen by image count and source type, mapper, undistortion, `sparse/0` layout. Done: `SfMStep` (one camera per source, sequential matching by default, exhaustive as a parameter, incremental `mapper` with relaxed registration since 2026-12-10) and `UndistortStep` (PINHOLE, `sparse/0`). IMG_2006 from video to trainer input in 238 s: frames 10 s, blur 1 s, SfM 225 s (matching ~150 s of it), undistortion 2 s; 247 of 250 images in one model, 0.78 px. With sequential matching on the GPU: 127 s. Brush reads the output (images in one folder per source). Automatic matcher: sequential for video, exhaustive on the GPU for photos only (exhaustive matching folded the IMG_2006 reconstruction: 32.3 vs 36.9 dB in Brush; see `DECISIONS.md`). Since 2026-12-22 video also gets loop pairs from a preemptive pass: sequential pairs alone split the 1000 frames of IMG_2065 into three models, and every pair took 3 h.
- GPU matcher in Metal (see SfM under open decisions), porting the validated PyTorch prototype. Since 2026-12-10 it also matches COLMAP's sequential pairs: 100% of `sequential_matcher`'s matches on IMG_2006 in 3.3 s. Matches written to the `matches` table, then `geometric_verifier`. Done: `GPUMatcher` (MPS matrix products and a top-2 kernel), used by the exhaustive matcher; identical to COLMAP's CPU brute force on 100 IMG_2006 frames and 21× faster; IMG_2006 end to end in 163 s with exhaustive GPU matching. Since 2026-12-22 one fused kernel, about twice as fast (`METAL_MATCHING.md`).
- Progress parsed from stdout, cancellation of the whole process group. Done: `ToolRunner` (SIGTERM to the group, SIGKILL after 5 s), progress per stage in the app.
- Diagnostics: share of registered images, number of models, mean reprojection error. Done: `ColmapModel` reads the binary model (same numbers as `model_analyzer`), `colmap/sfm.json`, summary in the app.
- Sparse point cloud and camera frusta in the preview (M4).
- Follow-up, approved by Pietro on 2026-12-22: SIFT extraction and bundle adjustment on Metal, steps in `METAL_PORT.md`. SIFT is our own code in StudioCore; the app ships its own COLMAP build with a changed Ceres (decided after spike C1); bundle adjustment on Metal is postponed until the app is used on longer videos (`DECISIONS.md`).
- Follow-up, approved by Pietro on 2026-12-22: geometric verification on Metal in place of `geometric_verifier`, and a fused matching kernel. Done: `GeometricVerifier` and `GPUMatcher`, see `METAL_MATCHING.md`.

**Verify:**

- On both reference datasets at least 95% of images registered in a single model. Passed 2026-12-10: IMG_2006 247 of 250 (sequential and exhaustive), truck 251 of 251 (exhaustive). But the truck model had ~90 cameras flipped and the exhaustive IMG_2006 model a misplaced block: the criterion does not catch wrong poses, hence the next one.
- On both reference datasets at least 95% of the reference cameras within 5° and 5% of the scene radius after a robust similarity alignment (`spike/scripts/pose_check.py`; truck against the 3DGS authors' model, IMG_2006 against the sequential global model that trained to 36.94 dB). Passed 2026-12-10 with the incremental mapper: IMG_2006 242 of 247 (98.0%), truck 251 of 251; the global mapper scored 59-63% on truck and on exhaustive IMG_2006. That IMG_2006 result was a lucky draw: `geometric_verifier`'s RANSAC is unseeded, and with 15 registration inliers IMG_2006 split on 10 of 16 verifications of the same matches (87.4-87.9%). With 10 inliers it gave one model of 246-247 frames at 98.0-99.2% on 8 of 8, and 244 of 247 (98.8%) end to end (`RealSfMCheck`, 2026-12-10).
- Cancelling mid-run leaves the step `failed`, and rerunning it succeeds. Passed 2026-12-10 (`RealSfMCancelCheck`).
- GPU matcher vs COLMAP CPU brute force on the same database: at least 99% of the CPU matches reproduced, and at least 10× faster. Passed 2026-12-10: 100% reproduced, none extra, 21× faster (`RealGPUMatcherCheck`, 100 IMG_2006 frames).
- Follow-up, matching and verification on Metal. Passed 2026-12-22: the matches of IMG_2065 are those of the previous matcher bit for bit (32,188 pairs) and 100% of COLMAP's on IMG_2006; no pair with 25 or more inliers differs from COLMAP's verification on the three scenes (`RealVerifierCheck`); cameras within 5° and 5%: IMG_2065 984 of 986, IMG_2006 246 of 246 on 8 of 8 seeds, truck 251 of 251.
- Follow-up, SIFT on Metal (S5), on truck, IMG_2006 and IMG_2065 against COLMAP's CPU SIFT: at least 99% of COLMAP's keypoints have a Metal keypoint within 0.5 px; registered images within 1%; at least 99% of the cameras within 5° and 5%; mean reprojection error within 0.02 px; extraction of the 1000 frames at least 4× faster. Passed 2026-12-22 on all three: at most 4 keypoints missing of 5.6 million, the same number of registered images, 99.2-100% of the cameras, errors within 0.01 px, extraction 8.6× faster.
- Postponed: follow-up, bundle adjustment on Metal, spike (C2, go or stop), on problems exported from IMG_2065 and truck: final cost within 0.1% of Ceres, at least 99% of the cameras within 5° and 5%, at least 3× faster than Ceres.
- Postponed: follow-up, bundle adjustment on Metal, end to end (C4): the S5 thresholds against the model made with Ceres, and the mapper at least 2× faster on IMG_2065.

### M3: training (~1 week)

- Integration of Brush (see "Integrating Brush" under decisions). Done: `Trainer.run` runs brush-cli, and since 2026-12-23 our own `igs`, under a pseudo-terminal (`ToolRunner` terminal mode) with progress, final evaluation and PLY snapshots. Runs live in `runs/<yyyyMMdd-HHmmss>/` (`ProjectStore.train`, `run.json` with status, parameters, trainer hash, dataset fingerprint and evaluations). The app bundles both programs and starts runs from its Training view. Snapshots are `export_<step>.ply`, the step zero-padded to the width of the step count (`export_05000.ply` in a 30k run). IMG_2006 (247 images at 1920×1080) trains 30k steps in 17 min from the app, 7k steps in 3 min.
- Few exposed parameters: iterations, SH degree. Done: steps, SH degree, and a switch that holds out every 8th image and scores it (off by default). Since 2026-12-22 also the refine interval (Brush's 200 by default). Since 2026-12-23 a trainer and a quality, Fast or High, whose steps follow from the number of photos; steps, SH degree and refine interval are left for Brush by steps.
- Live progress and preview, cancellation, multiple runs per project. Done: progress and elapsed time, Cancel, the project's runs listed with their score and duration. Since 2026-12-23 a run can be archived, 6-8 times smaller, and restored. The snapshots are shown in M4.

**Verify:**

- Spike metrics reproduced within noise. Passed 2026-12-10 (`RealBrushSpikeCheck`): truck, 30k steps, seed 42, every 8th image held out: 26.20 dB PSNR, SSIM 0.898 in 25.0 min, against 26.18 dB, 0.897 and 24.9 min in M0.
- Every run reproducible from its saved config. Brush is not deterministic, so this means the same settings, trainer and dataset, and a score within 0.25 dB (set from the measured spread, see `DECISIONS.md`). Passed 2026-12-10 (`RealTrainingReproCheck`): three 30k runs of IMG_2006 from one `run.json`, 37.27, 37.23 and 37.34 dB (spread 0.11 dB). At 7k steps the spread is 0.31 dB.

M3 accepted by Pietro on 2026-12-10; M1 to M3 merged into `main`.

### M4: preview (~1 week)

- MetalSplatter view for the live training preview and for trained runs, with orbit navigation. Done: `StudioPreview` target (MetalSplatter pinned at 464eb37). The Training tab shows the selected run, or the newest one, so a run shows while it trains: its newest `export_<step>.ply`, checked every 2 s. Brush exports every 1000 steps; superseded snapshots are deleted except every 5000th and the last. Frames are drawn on demand. Drag orbits, ⌥-drag or right-drag pans, scroll or pinch zooms (checked by Pietro on 2026-12-10).
- Sparse point cloud and SfM camera frusta; jump to the view of an SfM camera. Done: points and frusta of `dataset/sparse/0` drawn over the splats, each can be hidden; the view starts at the first SfM image and steps through the others.

**Verify:** preview updates while training without slowing it by more than ~10%; golden-image tests with tolerance.

- Golden images: passed 2026-12-10, five 128×128 renders (splats, overlay, both, a snapshot swap, a removed snapshot), at most 16 pixels off by more than 8 levels.
- Slowdown: passed 2026-12-10. Two 7k runs of IMG_2006 with the live preview took 176 s and 173 s, against 172-177 s in M3 without it; PSNR unchanged (35.3-35.4 dB). An earlier 235 s run was slowed by a game using the GPU.

M4 accepted by Pietro on 2026-12-10.

### M5: editor integration (~1 week)

- SuperSplat build bundled in the app, served by the scheme handler from the spike (same origin, `Range` support, per-request tokens). Done: `StudioEditor` target (`EditorSchemeHandler`, `EditorSession`); the app bundles `spike/tools/supersplat-v3.10.2/dist` as `Contents/Resources/dist` and shows SuperSplat in a third tab, Editor.
- Open a run's `.ply` in the editor; save edits back to `edits/<id>.ply` through `window.editor.files.export` and `WKDownloadDelegate`. Done: the Editor tab lists each finished run's newest export and the saved edits; Save writes `edits/<id>.ply` and `edits/<id>.json` (source, splat count, date; `ProjectStore.saveEdit`). The app asks before a reload would discard unsaved edits.
- A/B comparison between runs as two layers in the editor. Done: two selected files open as two layers (Save is disabled while comparing).
- Measure fps on a real trained scene (see the open point under decisions). Done: IMG_2006 at 30k steps (432,628 splats) loads in 0.6-0.7 s and orbits at 59-61 fps in a 1280×800 window, WebKit's 60 fps cap.

**Verify:** passed 2026-12-10, with `RealEditorCheck` (a real `WKWebView` running the SuperSplat build) and in the app.

- Load then export with no edits keeps positions, SH, scales and rotations bit-exact. Passed, after pairing splats by position: SuperSplat writes them in another order. Opacity within 1.1×10⁻⁵ in logit.
- An edit made through `window.editor` (select by property, delete) produces the expected splat count in the saved file. Passed.
- Load and save survive five consecutive app restarts (the scheme-handler race showed up only on some runs). Passed: five fresh editor sessions in one process (`RealEditorCheck`), and five consecutive app launches that each opened the 7k IMG_2006 run and saved it (317,184 splats each time, about 4 s per launch).
- By hand, checked by Pietro on 2026-12-10: the discard dialog, Open in Editor from a run's menu, and exports from SuperSplat's File menu through a save panel.

M5 accepted by Pietro on 2026-12-10; M4 and M5 merged into `main`.

**Total:** ~7-9 weeks.

## Risks

- **Brush has no release since v0.3.0 (Sep 2025)** and `main` builds against git branches of burn and of a cubecl fork. `Cargo.lock` pins their commits, but a deleted branch can make them unfetchable. Mitigated: `spike/tools/brush-main-d43bd1e/` holds the binary, the source tree and every dependency vendored with `cargo vendor` (1.0 GB); an offline build from it (`cargo build --release --locked --offline -p brush-cli`, empty `CARGO_HOME`) succeeded. The folder is outside git: back it up. Keep the trainer isolated in one module; msplat (2.7× faster, 0.8 dB lower) is the fallback.
- **SuperSplat and WebKit.** The editor depends on WebGPU in `WKWebView` and on the `window.editor` API of the pinned SuperSplat version; both are external. Upgrade SuperSplat only deliberately, rerunning the M5 checks. If WebGPU in `WKWebView` breaks, the fallback is opening the bundled build in Safari.
- **The pinned COLMAP still links against Homebrew dependencies** (faiss, Ceres, Boost, …) that keep upgrading. If an upgrade breaks it, build COLMAP 4.2.1 from its release tag and keep the binary in the project. Another COLMAP build changes the SfM and undistort fingerprints, so their outputs are recomputed (see `DECISIONS.md`).
- **Hard captures will make COLMAP fail.** M2 diagnostics are there to explain why, not to make every capture work.
