# Matching and geometric verification on Metal

**Status:** done on 2026-12-22, on the branch `feat/m2-metal-verifier`. Pietro chose route C for verification, a
full replacement of `geometric_verifier`, then the matching kernel. SIFT extraction and bundle adjustment are in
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

`GPUMatcher` now runs one kernel instead of two matrix products and a top-2 pass:

- a threadgroup takes 32 descriptors of A against all of B, multiplying 8×8 blocks with `simdgroup_matrix`
  and keeping best and second best as it goes, with no similarity matrix in memory;
- a work item names its query rows and its other image, so any set of pairs goes into one dispatch;
- the B·Aᵀ direction runs only for the rows of B that some row of A chose (6-7% of the rows on IMG_2065):
  the mutual check needs no other;
- the next batch's first pass runs while the CPU prepares this batch's second pass.

On all 35,703 pairs of IMG_2065 the matches are byte for byte those of the exhaustive run's database (32,188
pairs, 7,155,776 matches), and the loop pass finds the same 30,639 pairs. On IMG_2006 it reproduces all 484,520
matches of COLMAP's CPU brute force, with none extra (`RealGPUMatcherCheck`, overlap 5).

| | Before | Now |
|---|---|---|
| IMG_2065, loop pass | 45 s (`DECISIONS.md`) | 12.9 s |
| IMG_2065, matching | about 225 s (6.3 ms per pair on a sample of 2,779) | 93 s |

The 1 GiB of similarity matrices is gone; the descriptors as float32 stay (2.9 GB for 1000 frames). The kernel
reaches 3 TFLOPS of the roughly 8 this GPU has in theory, so there may be more to gain.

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
- **C. A full replacement of `geometric_verifier`.** Chosen. Ported as it is, the 6-point solver factors a 31×31 matrix and finds
  the roots of a degree-15 polynomial, in double precision, which Apple GPUs do not have; the refinement uses
  Ceres's TinySolver. Photos with EXIF focal lengths and projects with several cameras take two other paths
  (5-point plus 7-point, 7-point alone).
- **D. A threshold on raw matches** (25 instead of 15, `DECISIONS.md`, 2026-12-22).

What A, B and D would have given on the 32,188 pairs, measured before the choice. A, B and A with B were timed on a quiet machine; today's time is the one in
`DECISIONS.md` for the same pairs (2026-12-22, "Long videos"), because another job disturbed the repeat; D is
estimated from the samples:

| Option | Wall time | CPU time | Verified pairs lost |
|---|---|---|---|
| today | 246 s | | |
| D, 25 raw matches | about 140 s | | 0.34% |
| A, 2,000 trials | 71 s | 895 s | 8 of 1,495 on the sample, against 3 when today's options are simply rerun |
| B, filter | 38 s, plus 6.5 s of GPU in PyTorch | 464 s | 0.12% (23 of 19,294, 19 inliers at most) |
| A and B | 21 s, plus the same GPU time | 261 s | both of the above |

The filter of B (`spike/scripts/pair_filter.py`, PyTorch on MPS, float32): 512 samples per pair,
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

### What was built

C without COLMAP's minimal solvers. Every model COLMAP fits to a pair is also a fundamental matrix, so the GPU
only needs the 7-point solver, which works in float32, and the CPU brings the best samples to COLMAP's model:

1. **`GeometrySearch`, on the GPU:** 4,096 fundamental matrices from 7 matches and 512 homographies from 4 per
   pair, scored with COLMAP's MSAC on up to 512 matches. The best of each group of 32 trials comes back.
2. **`EpipolarModels`, in double precision:** the best candidates become a pose, a pose with an unknown focal
   (shared, or of one view) or a free fundamental matrix, and Levenberg-Marquardt refines them on their
   inliers. One solver does all four, since they differ only in the parameters behind the matrix. Four
   candidates are refined for a clear pair, sixteen for a weak one.
3. **`GeometricVerifier`:** COLMAP's choice between epipolar geometry, plane or rotation, watermark and no
   geometry, and the same rows in `two_view_geometries`.

It takes 3.1 s on the 32,188 pairs of IMG_2065, against 246 s, and 2.2 s on the 26,185 of truck. The samples are seeded by the pair, so a run is
repeatable, which COLMAP's is not.

Differences from COLMAP, all deliberate:

- **An estimated focal cannot go below a quarter of the image size** (127° along the long side). Without the
  limit the refinement explained unrelated images with focals of 30-200 px: 222 wrong pairs on IMG_2065 instead
  of 58.
- The essential matrix is stored only when both focals are known. COLMAP also stores the one of an estimated
  focal when it judges the focal reliable. The incremental mapper reads neither.
- Homographies are refitted on normalized points, which finds more inliers than COLMAP's fit on raw pixels. A pair
  is planar when its homography has more than a share of the epipolar inliers, and COLMAP's 0.8 then made 30% more
  pairs planar than COLMAP on IMG_2006, and the mapper slower. The share is 0.83, which gives about COLMAP's
  number: 261 against 264-282 on IMG_2006, 2,074 against 2,139 on IMG_2065.
- Only SIMPLE_RADIAL cameras without distortion are accepted, the ones `SfMStep` creates. Another model is an
  error, to be handled when the Neo 2's camera model is decided.

### Accuracy

COLMAP does not agree with itself, as its RANSAC is unseeded, so its own spread is the measure. "Wrong" pairs are
those whose inliers do not fit the poses of the reference model (`spike/scripts/pair_truth.py`):

| | Verified | Lost | Extra | Right | Wrong |
|---|---|---|---|---|---|
| IMG_2065, COLMAP | 19,294 | | | 19,219 | 54 |
| IMG_2065, COLMAP again | 19,259 | 83 | 48 | 19,184 | 54 |
| IMG_2065, ours | 19,359 | 93 | 158 | 19,275 | 58 |
| IMG_2006, COLMAP | 5,846 | | | 5,844 | 0 |
| IMG_2006, COLMAP again | 5,838 | 22 | 14 | 5,836 | 0 |
| IMG_2006, ours | 5,887 | 16 | 57 | 5,884 | 0 |

No pair with 25 or more inliers in one is missing from the other, on these and on truck (`RealVerifierCheck`).

The mapper on our geometries, cameras within 5° and 5% of the reference:

| Scene | Cameras | Mean error |
|---|---|---|
| IMG_2065, 1000 frames | 984 of 986, median 0.06° | 0.665 px (COLMAP 0.667) |
| IMG_2006, 250 frames, 8 seeds | 246 of 246 in 8 of 8, median 0.03-0.07° | 0.828-0.830 px (0.829-0.830) |
| truck, 251 photos | 251 of 251, median 0.07° | 0.564 px (0.563) |

The whole `SfMStep` on truck (`RealSfMCheck`): 251 of 251 photos, all within tolerance, 0.574 px.

IMG_2065 in the app (Debug build, automatic matching, quiet machine): SfM in 8 min 23 s, of which extraction 2 min
13 s (still COLMAP's), loop pairs and matching 1 min 50 s, verification 4 s, mapping 4 min 16 s. One model of 985
of 1001 images, 0.66 px, 984 of 986 cameras within tolerance of the exhaustive model.

## Open points

- **Not measured on real data:** photos with an EXIF focal length and projects with several cameras. Synthetic
  tests cover both, but no dataset here does.
- **Strong lens distortion** (the Neo 2 at 119.8° FOV) bends epipolar lines. COLMAP's estimators without a focal
  prior ignore it too; to be checked on the first capture.
- `SfMStep` is at version 8 here and also on `feat/m2-metal-sift` (S4 of `METAL_PORT.md`), with different outputs.
  Merged, it must be 9, or a project computed with one of the two would pass for up to date.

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
