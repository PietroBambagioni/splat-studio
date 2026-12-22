# Matching and geometric verification on Metal

**Status:** plan proposed on 2026-12-22 at Pietro's request; nothing here is in the product yet. The
decisions it needs from him are in `PENDING_DECISIONS.md`. SIFT extraction and bundle adjustment are in
`METAL_PORT.md`, worked on from another account.

## Why they were not in the plan

- **Matching** already runs on Metal, in our own `GPUMatcher`. `METAL_PORT.md` first left it as it is and
  pointed at the fused kernel noted in `DECISIONS.md` (2026-12-10, GPU matcher) as the next step.
- **Geometric verification** was left out without a reason, although its 4.1-6.3 min per 1000 frames are
  more than SIFT's 2.3-2.9 min. Since e806c15 `METAL_PORT.md` says both are worked on from another account.

## Where the time goes

IMG_2065, the 35,703 pairs the app matches (sequential plus loop pairs), 32,188 of them with 15 or more raw
matches.

**Matching.** `GPUMatcher` computes A·Bᵀ and B·Aᵀ with MPS, writes both similarity matrices to memory and
reads them back for the top-2. It joins partners into one product only when their image indices are
consecutive; loop pairs rarely are, so most products cover one pair, and the CPU waits for each.

**Verification.** Our cameras share one unknown focal length, so COLMAP 4.2.1 estimates each pair with
`EstimateSharedFocalTwoViewGeometry`: LO-RANSAC over PoseLib's 6-point solver, then a homography. RANSAC
stops early on a good pair. On a pair without a common geometry it runs all 10,000 trials. Measured with
`geometric_verifier` on random samples of those 32,188 pairs, in CPU seconds:

| Pairs | Number | CPU per pair | Total | Share |
|---|---|---|---|---|
| verified (15+ inliers) | 19,294 | 0.024 s | 470 s | 12% |
| degenerate | 12,894 | 0.267 s | 3,440 s | 88% |

So 88% of the stage goes into pairs that contribute nothing to the model.

## Part 1: matching

A prototype (`spike/scripts/fused-matcher/`) replaces the two products and the
top-2 kernels with one kernel:

- a threadgroup takes 32 descriptors of A against all of B, multiplying 8×8 blocks with `simdgroup_matrix`
  and keeping best and second best as it goes, with no similarity matrix in memory;
- a work item names its query rows and its other image, so any set of pairs goes into one dispatch;
- the B·Aᵀ direction runs only for the rows of B that some row of A chose (6-7% of the rows on IMG_2065):
  the mutual check needs no other;
- the next batch's first pass runs while the CPU prepares this batch's second pass.

On all 35,703 pairs of IMG_2065 the matches are byte for byte those in the database of the exhaustive run
(32,188 pairs, 7,155,776 matches), and the loop pass finds the same 30,639 pairs. Release builds, with other
jobs on the machine:

| | `GPUMatcher` | Prototype |
|---|---|---|
| IMG_2065, loop pass | 45 s (`DECISIONS.md`) | 14.5 s |
| IMG_2065, matching | about 225 s (6.3 ms per pair on a sample of 2,779, quiet machine) | 110 s (2.6-3.1 ms per pair on that sample) |
| IMG_2006 (250 frames), loop pass | 5.2 s | 1.0 s |
| IMG_2006, matching | 13.2 s | 4.5 s |

About 4.5 min become 2.1 on 1000 frames. The kernel reaches 3 TFLOPS of the roughly 8 this GPU has in
theory, so there may be more to gain. The 1 GiB of similarity matrices goes away; the descriptors as float32
stay (2.9 GB for the 1000 frames), as today.

What did not help: descriptors kept as uint8 and converted in threadgroup memory (2.4 against 2.9 TFLOPS),
and fast math (no gain). Loops over the arrays of matrices must be unrolled (`clang loop unroll(full)`):
otherwise the kernel is 6-8× slower.

## Part 2: verification

### Options

- **A. Fewer trials.** `--TwoViewGeometry.max_num_trials 2000` is a COLMAP option: one line in `SfMStep`.
- **B. A Metal filter before COLMAP.** A pair that passes COLMAP's test has 15 inliers to an epipolar
  geometry, so also to a fundamental matrix. The filter fits fundamental matrices to random 7-point samples
  on the GPU and drops the pair when none reaches 14 inliers. COLMAP then verifies the pairs that are left,
  with its own estimator and defaults.
- **C. A full port that replaces `geometric_verifier`.** The 6-point solver factors a 31×31 matrix and finds
  the roots of a degree-15 polynomial, in double precision, which Apple GPUs do not have; the refinement uses
  Ceres's TinySolver. Photos with EXIF focal lengths and projects with several cameras take two other paths
  (5-point plus 7-point, 7-point alone), each to be ported.
- **D. A threshold on raw matches** (25 instead of 15, `DECISIONS.md`, 2026-12-22).

Verification of the 32,188 pairs. A, B and A with B were timed on a quiet machine; today's time is the one in
`DECISIONS.md` for the same pairs (2026-12-22, "Long videos"), because another job disturbed the repeat; D is
estimated from the samples:

| Option | Wall time | CPU time | Verified pairs lost |
|---|---|---|---|
| today | 246 s | | |
| D, 25 raw matches | about 140 s | | 0.34% |
| A, 2,000 trials | 71 s | 895 s | 8 of 1,495 on the sample, against 3 when today's options are simply rerun |
| B, filter | 38 s, plus 6.5 s of GPU in PyTorch | 464 s | 0.12% (23 of 19,294, 19 inliers at most) |
| A and B | 21 s, plus the same GPU time | 261 s | both of the above |

The filter as measured (`spike/scripts/pair_filter.py`, PyTorch on MPS, float32): 512 samples per pair,
points in one isotropic scale, null space by Gauss-Jordan elimination, cubic in closed form, squared Sampson
error up to 16 px² (COLMAP's 4 px). Pairs with more than 128 raw matches skip it: 95% of the degenerate pairs
have 43 or fewer.

| | Pairs | Rejected by the filter | Time (PyTorch, shared GPU) |
|---|---|---|---|
| IMG_2065 | 32,188 | 12,390: 12,367 of 12,894 degenerate pairs (95.9%) and 23 of 19,294 verified | 6.5 s |
| IMG_2065, every pair | 362,518 | 331,354: 331,310 of 334,542 degenerate pairs (99.0%) and 44 of 27,976 verified | 70 s |
| truck (251 photos, every pair) | 26,185 | 11,739 | 6.2 s |
| IMG_2006 (250 frames) | 6,347 | 319 | 1.7 s |

The threshold is the trade-off, on the samples (512 trials): 12 inliers rejects 83% of the degenerate pairs,
14 rejects 95.4%, both without losing a verified pair; 15 rejects 97.9% and loses 0.33%.

End to end, `geometric_verifier` and the mapper with `SfMStep`'s options, largest model of each run. The
references are the 3DGS authors' model for truck, the exhaustive model for IMG_2065 and a run with today's
options for IMG_2006; cameras within 5° and 5% of the scene radius:

| Scene | Verification | CPU time (busy machine) | Verified pairs | Cameras |
|---|---|---|---|---|
| IMG_2065, 1000 frames | filter | 604 s | 19,257 | 985 of 986, median 0.07° |
| | 2,000 trials | 888 s | 19,158 | 985 of 986, median 0.05° |
| IMG_2006, 250 frames | today, 2 runs | 79 and 50 s | 5,846 and 5,838 | 246 of 246, median 0.02° between the two |
| | filter, 2 runs | 37 and 34 s | 5,840 and 5,852 | 246 of 246 twice, median 0.04° and 0.02° |
| | 2,000 trials, 2 runs | 70 and 42 s | 5,835 and 5,839 | 246 of 246 twice, median 0.06° and 0.01° |
| truck, 251 photos | filter | 363 s | 12,530 | 251 of 251, median 0.07° |
| | 2,000 trials | 759 s | 12,449 | 251 of 251, median 0.07° |

### Recommendation

**A now, B after matching.** A is one line and takes 175 of the 208 s that B would save on a 1000-frame video;
the cameras on the three scenes are the same with either. B saves about 30 s more per video and has two other
merits: it leaves COLMAP's defaults to the pairs that make the model (A verified 19,158 of them end to end, B
19,257), and it makes matching every pair of many photos practical. On every pair of IMG_2065, verified in 2
hours, the samples give about 2 min with B and about 30 with A. So B is worth writing if large photo sets
matter, and optional for video. C could save at most what B leaves, under a minute per 1000 frames, for three
estimators to port and maintain: rejected. D saves less than A.

## Steps

Each step ends with a check. A failed check stops the part and goes into `DECISIONS.md`.

1. **V0, StudioCore: 2,000 trials.** The option in `SfMStep`. *Check:* the E thresholds, already met on the three
   scenes with the prototype runs above; repeat IMG_2006 on 8 fresh verifications, as for the 10-inlier change.
2. **M1, StudioCore: the fused kernel in `GPUMatcher`.** Same API and same rule; the MPS products and the two
   top-2 kernels go. The existing tests stay as they are, plus scattered partners, images whose feature count
   is not a multiple of 32, and images without features. *Check:* `RealGPUMatcherCheck` reproduces 100% of
   COLMAP's matches with none extra; the 32,188 pairs of IMG_2065 are identical to the exhaustive run's; at
   least 2× faster than today's matcher on a quiet machine.
3. **V1, StudioCore: the pair filter (if approved).** A Metal kernel in which each thread draws one 7-point
   sample, solves it and counts inliers; the generator is seeded with the pair id, so a run is repeatable.
   `ColmapDatabase` also reads keypoint positions. Tests first, on synthetic pairs: a general scene, a plane and a pure rotation
   with outliers are kept, random matches are rejected, degenerate samples (repeated or collinear points) do
   no harm. *Check:* on IMG_2065 at least 99.8% of the verified pairs kept and at least 95% of the degenerate
   ones rejected.
4. **V2, StudioCore: `SfMStep`.** The filter runs between matching and `writeMatches`, for every matcher;
   rejected pairs are not written, and COLMAP's default trials come back.
5. **E, end to end.** `RealSfMCheck` on truck, IMG_2006 and IMG_2065. *Check, proposed for `PLAN.md`:*
   registered images within 1% of the run with today's options, at least 99% of its cameras within 5° and 5%,
   mean reprojection error within 0.02 px, and on IMG_2065 verification at least 3× faster with V0, 5× with V1.

V0 and V2 raise the step version, so every project recomputes its SfM: best released together with S4 of
`METAL_PORT.md`, which changes the same step.

## Risks

- **Weak pairs.** IMG_2006 holds together through pairs with 15-60 inliers (`DECISIONS.md`, 2026-12-10, "The
  mapper registers images with 10 inliers"). The filter loses pairs with 19 inliers or fewer, and few of them;
  the two reconstructions with each option came out whole, but E has to repeat them more often.
- **Not measured:** photos with an EXIF focal length and projects with several cameras. COLMAP uses other
  estimators there; the argument still holds, since an essential matrix and a homography also imply a
  fundamental matrix. No dataset here covers them, and COLMAP's cost per pair will differ.
- **Strong lens distortion** (the Neo 2 at 119.8° FOV) bends epipolar lines. COLMAP's uncalibrated estimators
  ignore distortion too, so the filter should not lose more than they do; to be checked on the first capture.
- **Timings** other than those marked as quiet were taken while other jobs used the machine.

## Sources

- COLMAP 4.2.1 source: `estimators/two_view_geometry.{h,cc}`, `estimators/solvers/relpose_shared_focal.cc`,
  `optim/{ransac,loransac}.h`, `controllers/feature_matching_utils.cc`; `scene/database_cache.cc` and
  `sfm/incremental_mapper_impl.cc` for what the mapper reads (inlier matches and configuration, not F, E or H).
- [PoseLib](https://github.com/PoseLib/PoseLib) at fa7280f: `solvers/relpose_6pt_focal.cc`,
  `solvers/relpose_7pt.cc`.
- [Fixing the RANSAC Stopping Criterion](https://arxiv.org/abs/2503.07829), the stopping rule COLMAP uses.
- GPU verification elsewhere is CUDA or PyTorch: [CuSfM](https://arxiv.org/abs/2510.15271),
  [InstantSfM](https://arxiv.org/abs/2510.13310). A web search on 2026-12-22 found no RANSAC for epipolar
  geometry in Metal.
- [kryuchenko/colmap-metal](https://github.com/kryuchenko/colmap-metal): its matcher (`sift_metal.mm`) computes
  each distance with plain dot products; that approach gave 0.44 TFLOPS here against 2.3 for the 8×8 blocks,
  measured together on a shared GPU.
- Measured on this Mac on 2026-12-22 on copies of `video/exp_2065_1000x4_exh/colmap/database.db`, on the 250
  frames of `video/loopmap_2006/images` and on truck.
