# SIFT extraction and bundle adjustment on Metal

**Status:** approved by Pietro on 2026-12-22 as a follow-up of M2, with route A for SIFT; part 1 is
in the product, on `feat/m2-metal-sift`. The mapper got faster on the CPU instead, in our own COLMAP build (`tools/colmap/`); part 2 is postponed until the app is used on longer videos (`DECISIONS.md`). The spikes (S1, S2, C0-C2)
live in `spike/` and need no approval.

COLMAP's GPU code is CUDA only, so on this Mac it extracts SIFT, verifies pairs and solves bundle
adjustment on the CPU. Matching already runs on our own Metal code (`GPUMatcher`). This plan moves two
more stages to the GPU: SIFT extraction (part 1), and bundle adjustment, by porting Caspar, COLMAP's CUDA
bundle adjuster, to Metal (part 2).

## Where the time goes

SfM of the 1000 frames of IMG_2065 (1080×1920) with today's defaults (loop pairs, lighter global
bundle adjustment):

| Stage | Runs on | Time | Part |
|---|---|---|---|
| SIFT extraction, `feature_extractor` | CPU, COLMAP | 2.3-2.9 min | 1 |
| Loop pairs and matching, `GPUMatcher` | GPU, ours | about 6.6 min (one run, loaded machine) | |
| Geometric verification, `geometric_verifier` | CPU, COLMAP | 4.1-6.3 min | |
| Mapping, `mapper` | CPU, COLMAP | 5.9 min, of which 3.3 min global bundle adjustment | 2 |
| Undistortion | CPU, COLMAP | 0.2 min | |

That is 19-22 min; training the same frames takes 23-57 min. Part 1 should save about 2 min: Metal
ports of the same SIFT report 3-6× on the whole extraction (below). Part 2 should save 2-3 min if Metal
bundle adjustment is about 5× faster than Ceres on the global bundle adjustments; local bundle
adjustment has not been timed on its own. Matching and verification are worked on from another account;
both efforts change `SfMStep`, so S4 has to be merged with that work.

## Part 1: SIFT extraction

### What COLMAP computes now

`SfMStep` runs `feature_extractor` with `--FeatureExtraction.use_gpu 0`. Homebrew's build reports
"without GPU support", and COLMAP's own GPU SIFT (SiftGPU) needs CUDA or OpenGL. The CPU path is VLFeat's
`vl_sift`; the covariant detector runs only with affine shapes or domain size pooling, both off. With
COLMAP 4.2.1's defaults (`feature/sift.h`, `feature/sift.cc`, `feature/extractor.cc`, `sensor/bitmap.cc`):

- the image is decoded by OpenImageIO and turned grey as round(0.2126 R + 0.7152 G + 0.0722 B);
- images over 3200 px are downscaled first (our 1080×1920 frames are not);
- `first_octave -1` upsamples the image 2× (the base octave of a frame is 2160×3840), then 4 octaves of
  3 levels;
- peak threshold 0.02/3, edge threshold 10, at most 2 orientations per keypoint;
- above 8192 features, whole DoG levels are dropped, finest first;
- descriptors are L1-root normalized (RootSIFT), scaled to norm 512 and stored as uint8; keypoints as 6
  float32 (position and affine shape), the layout `ColmapDatabase.keypointScales()` reads.

### What exists

- [kryuchenko/colmap-metal](https://github.com/kryuchenko/colmap-metal): a personal COLMAP fork with a
  Metal port of the VLFeat code path (`src/colmap/feature/sift_extract_metal.mm`, 637 lines, shaders
  compiled at run time), plus Metal matching and PatchMatch stereo. Its `METAL.md`, measured on 4.2.1:
  on 8 images of 4K, 114,820 keypoints against the CPU extractor's 114,818 (first octave -1), each with
  a counterpart, median position difference 0 px, descriptor distance 1.2-1.3 at the 95th percentile
  (norm 512); the whole command in 1.0 s against 6.2 s (M5 Max, 14 threads). One machine, no unit
  tests. COLMAP's BSD license.
- [byplay-io/colmap-metal](https://github.com/byplay-io/colmap-metal): Metal SIFT taken from
  [SIFTMetal](https://github.com/lukevanin/SIFTMetal) (Swift, MIT), which follows the IPOL "Anatomy of
  the SIFT Method" code rather than VLFeat, so its features differ from COLMAP's. 4.3 s against 26.6 s
  on 53 images of 1920×1536. Built on COLMAP's main of April 2026.
- CUDA only: SiftGPU's CUDA path, [PopSift](https://github.com/alicevision/popsift),
  [CudaSift](https://github.com/Celebrandil/CudaSift).

### How it ships

- **A. Our Metal SIFT in StudioCore**, in Swift and Metal like `GPUMatcher`: a port of the VLFeat path,
  with kryuchenko's port as the reference. It writes keypoints and descriptors into the COLMAP database;
  Homebrew's COLMAP does the rest as now.
- **B. A COLMAP build with kryuchenko's extractor**, shipped with the app instead of Homebrew's.

Decided: A. It repeats what worked for matching (our code under our tests, Homebrew's COLMAP
untouched), it does not wait for part 2, and the descriptors can go to the matcher without the database
round trip. B is less code, but it makes maintaining a COLMAP build the price of about 2 minutes. If
part 2 ships a COLMAP build anyway, A keeps working with it.

Without `feature_extractor`, something must create COLMAP's camera, rig, frame and image rows:

- `colmap feature_importer` with an empty feature file per image (an image without a file is skipped).
  COLMAP's `ImageReader` makes the rows as the extractor does (SIMPLE_RADIAL, one camera per folder,
  focal prior from EXIF) and writes empty keypoints and descriptors, which we then replace. It reads
  the images on one thread (`controllers/feature_extraction.cc`): to be timed.
- Writing every row ourselves: faster, but StudioCore then depends on COLMAP 4.x's rig and frame tables
  and on its focal-prior rule.

### Steps

Each step ends with a check. A failed check stops the part and goes into `DECISIONS.md`.

1. **S1, spike: measure the existing port.** Read kryuchenko's diff against upstream before building it
   (a personal fork, and CMake runs code at build time), then build it in `spike/tools/`. Extract truck
   (251 photos), the 250 IMG_2006 frames and the 1000 IMG_2065 frames with its Metal SIFT and with
   Homebrew's CPU SIFT. Compare the features with a script in `spike/scripts/` (counts, positions,
   scales, descriptor distances), then run the rest of our pipeline on the Metal features and
   `pose_check.py` against the reference models. If the fork's database differs from 4.2.1's, copy the
   features into one made by Homebrew's COLMAP. *Check:* at least 4× faster than the CPU extractor on
   the 1000 frames, and the M2 criteria still met; otherwise part 1 stops. **Passed on 2026-12-22:**
   4.9× (28.6 s against 141.5 s) with four extractors in parallel, only 2× with one; numbers in
   `DECISIONS.md`. So S3 has to overlap the work on several frames from the start.
2. **S2, spike: COLMAP's rows.** Time `feature_importer` with empty files on the 1000 frames, replace
   keypoints and descriptors from Python, and check that `geometric_verifier` and `mapper` accept the
   database. *Check:* under 15 s; otherwise we write the rows ourselves. **Passed on 2026-12-22:** 7.1 s,
   the same rows as the extractor's, and the same IMG_2006 model from the filled database. S4 uses the
   importer.
3. **S3, StudioCore: the Metal SIFT.** Kernels for the 2× upsampling, the separable Gaussian blur of
   each level, DoG, extrema with VLFeat's sub-pixel refinement and edge test, orientation histograms,
   descriptors, and the compaction of the surviving keypoints. JPEG decoding on CPU threads
   (libjpeg-turbo, as in COLMAP), overlapped with the GPU work on other frames. Tests first: synthetic
   images (a blob at a known position and scale, a rotated copy for orientations and descriptors), the
   level-wise cap, and a texture against COLMAP output kept as a fixture. *Check:* the texture and real
   frames within the S5 thresholds. **Passed on 2026-12-22:** the same features on the texture, 4 of
   COLMAP's 5.6M keypoints missing on the 1000 frames, 13.8 s against 141.5 s (`DECISIONS.md`).
4. **S4, StudioCore: `SfMStep`.** Extraction through the Metal SIFT and the importer, the step version
   bumped to 8, progress and cancellation as for matching, images over 3200 px reduced as COLMAP
   reduces them. `RealSIFTCheck`, made in S3 and gated by environment variables like the other real
   checks, compares with `feature_extractor` on real frames. **Done on 2026-12-22:** the same tables as
   `feature_extractor` on a project with several cameras, and the same IMG_2006 model (`DECISIONS.md`).
5. **S5, end to end.** `RealSfMCheck` on truck, IMG_2006 and IMG_2065. *Check, proposed as the Verify
   criterion in `PLAN.md`:* at least 99% of COLMAP's keypoints have a Metal keypoint within 0.5 px; the
   registered images within 1% of the run with COLMAP's SIFT; at least 99% of its cameras within 5°/5%;
   mean reprojection error within 0.02 px; extraction of the 1000 frames at least 4× faster. **Passed on
   2026-12-22** (`DECISIONS.md`).

## Part 2: bundle adjustment

### What runs now

The mapper solves its bundle adjustments with Ceres on the CPU: dense Schur up to 50 images, sparse
Schur up to 1000, iterative Schur above (`estimators/bundle_adjustment_ceres.{h,cc}`); a 1000-frame video
sits at the boundary. On IMG_2065 the global bundle adjustments take 3.3 of the mapper's 5.9 min.

### Caspar

Since 4.1.0 the mapper can solve bundle adjustment with Caspar instead of Ceres
(`--Mapper.ba_global_backend CASPAR`, `--Mapper.ba_local_backend CASPAR`); the release notes call it
"often 1-2 orders of magnitude faster" than Ceres's CUDA backends. Caspar is a
[SymForce](https://github.com/symforce-org/symforce/tree/main/symforce/caspar) extension (Apache-2.0):
factors are written as symbolic Python, and Caspar generates the CUDA kernels and the solver that runs
them. In COLMAP 4.2.1:

- `CASPAR_ENABLED` needs CUDA (CMake stops otherwise) and compute capability 7.5; it runs in float32
  unless built with `CASPAR_USE_DOUBLE`;
- `src/thirdparty/Symforce-Caspar/` holds the generated code: 237 float32 kernels, a 661 KB `solver.cc`,
  the runtime (`memops.cuh`, 35 KB, plus `shared_indices.cu`, `solver_tools.cu`, `sort_indices.cu`), and
  `caspar_generate.py`, which defines 15 factor variants for each of SIMPLE_RADIAL, our model, and
  PINHOLE;
- the adapter between COLMAP's reconstruction and Caspar is `estimators/bundle_adjustment_caspar.cc`
  (40 KB) with `estimators/caspar/caspar_model_adapter.h` (49 KB).

The generator itself is `symforce/caspar/` in SymForce: about 160 KB of Python, and Jinja templates for
the kernels (`kernel.cu.jinja`, 4 KB) and the solver (`solver.cc.jinja`, 37 KB).

### What porting it to Metal means

On the right, this Mac's M4 Pro: limits read from `MTLDevice`, features compiled in a probe kernel.

| Caspar on CUDA | On Metal |
|---|---|
| 1024-thread blocks with up to 40 KB of static shared memory; 52 of the 237 kernels use more than 32 KB | 32 KB of threadgroup memory and up to 1024 threads: threadgroups of 512, or shared buffers sized by the generator for the threadgroup |
| cooperative groups (`labeled_partition`, `binary_partition`, `reduce`) that add up the contributions of threads writing the same node | no equivalent; segmented sums over the sorted indices with `simd_prefix_exclusive_sum`, `simd_shuffle_up` and `simd_ballot` |
| `atomicAdd` on float | `atomic_fetch_add_explicit` on `atomic_float` |
| CUB's radix sort (`sort_indices.cu`) | no CUB: MPSGraph's sort, MLX's Metal sort kernels (MIT), or our own |
| `cudaMalloc` and 193 `cudaMemcpy` calls in `solver.cc` | shared buffers in unified memory, so most copies disappear |
| `__syncthreads`, `fma`, `sincosf`, `ldexpf` | `threadgroup_barrier`, `fma`, `sincos`, `ldexp` |
| float32, or float64 on request | float32 only: Apple GPUs have no double |

Three layers change:

1. the runtime (`symforce/caspar/source/runtime/`), rewritten in Metal;
2. the generator, which gets a Metal target: kernel and solver templates, and the places in
   `code_generation/` that print CUDA;
3. COLMAP's adapter, built against the Metal runtime instead of `colmap/util/cuda.h`, with CMake
   accepting Caspar without CUDA.

The code would live in two forks, SymForce for the generator and COLMAP 4.2.1 for the generated code and
the adapter, each a few commits on top of the upstream tag, as kryuchenko keeps his. The host side would
be C++ with [metal-cpp](https://developer.apple.com/metal/cpp/) (Apple, Apache-2.0), since COLMAP is C++.

### Steps

1. **C0, spike: our own COLMAP build.** COLMAP 4.2.1 from source (Release, CUDA and GUI off) against
   Homebrew's libraries, in `spike/tools/`, reusing S1's build setup. *Check:* on the IMG_2065 and
   IMG_2006 databases, the same registered images, at least 99% of the cameras within 5°/5% of
   Homebrew's build, and no slower. Then time local against global bundle adjustment from the log
   timestamps, with a log line added if needed. **Passed on 2026-12-22:** 74 s global, 58 s local of 240 s.
2. **C1, spike: a CPU baseline.** The same build with Ceres on Accelerate's sparse Cholesky
   (`sparse_linear_algebra_library_type = ACCELERATE_SPARSE`): a few lines. Homebrew's Ceres links
   Accelerate, and its CMake package lists the `AccelerateSparse` component. *Check:* the mapper time
   on IMG_2065. If this removes most of the bundle adjustment time, part 2 stops, and the question
   becomes whether to ship our build for that alone. **Done on 2026-12-22:** with two more changes inside
   Ceres, bundle adjustment goes from 131 to 59 s and the mapper from 240 to 175 s, on Homebrew's COLMAP.
   Part 2 is postponed here (`DECISIONS.md`): C2-C5 wait for videos longer than IMG_2065.
3. **C2, spike: one variant on Metal.** The runtime and the generator for SIMPLE_RADIAL with every
   parameter free (the BASE variant), a standalone solver, and bundle adjustment problems exported from
   our IMG_2065 model (984 images, 281k points) and from truck. Kernels checked on random inputs against
   SymForce's C++ code for the same expressions. *Check, go or stop:* final cost within 0.1% of Ceres on
   the same problem, at least 99% of the cameras within 5°/5%, at least 3× faster than Ceres.
4. **C3: the whole backend.** All 30 variants generated, the adapter ported, COLMAP built with the Metal
   backend, and COLMAP's own `bundle_adjustment_caspar_test` passing.
5. **C4, end to end.** `RealSfMCheck` with Caspar for the global bundle adjustment, and for the local one
   if C0 shows it matters, on truck, IMG_2006 and IMG_2065. *Check, proposed for `PLAN.md`:* the S5
   thresholds against the model made with Ceres, and the mapper at least 2× faster on IMG_2065.
6. **C5, product.** The app runs our COLMAP build instead of Homebrew's, bundled like brush-cli and still
   linking Homebrew's libraries. `ToolIdentity` covers it, so every project recomputes SfM once;
   `SfMStep` passes the backend option.

### Risks

- Float32 on large scenes. Caspar runs in float32 on CUDA too (COLMAP sorts its factors by camera "to
  improve float32 numerical quality"), but only C2 will tell on our scenes, and there is no double to
  fall back on.
- The segmented sums replace the core of `memops.cuh`. Their speed on Apple GPUs is the main unknown of
  C2.
- Caspar is experimental upstream. Every COLMAP update means regenerating and rebasing both forks, so we
  stay pinned to 4.2.1, as now.
- Our build links Homebrew's libraries, so a Ceres, SuiteSparse or OpenImageIO upgrade can break it, as
  it can break the pinned formula today. A static build (vcpkg) removes that risk at the cost of more
  build work.
- The gain is bounded: 2-3 min per 1000 frames if C2 holds.

## Order and size

S1 and C0 share the build setup and come first. Then S2-S5 put part 1 in the product while C1 and C2
run as spikes. C3-C5 follow only if C2 passes and Pietro approves shipping our COLMAP.

| Steps | Rough size |
|---|---|
| S1, S2 | 1-2 days |
| S3-S5 | 3-5 days |
| C0, C1 | 1-2 days |
| C2 | 1-2 weeks |
| C3-C5 | 1-2 weeks |

Builds and timings need quiet windows booked in `MACHINE_SHARING.md` (the Root session trains on the GPU
at night). Building COLMAP needs no new Homebrew package: only CGAL was missing, and it serves the
meshing we do not use (`CGAL_ENABLED=OFF`). Configure with Homebrew and the system alone in `PATH`:
with Anaconda's `bin` in it, CMake takes gflags, glog and fmt from there and the binary aborts at start.

## Decisions for Pietro

1. This work in `PLAN.md` as a follow-up of M2, with the S5, C2 and C4 checks as its Verify criteria:
   approved on 2026-12-22.
2. Part 1, route A or B: A, on 2026-12-22.
3. After C2, in `PENDING_DECISIONS.md`: the app ships our own COLMAP build with a Metal Caspar backend
   instead of Homebrew's.

## Sources

- [COLMAP 4.1.0 release notes](https://github.com/colmap/colmap/releases/tag/4.1.0) and
  [Radiance Fields on Caspar](https://radiancefields.com/colmap-4.1.0-ships-caspar-gpu-bundle-adjustment-and-native-360-reconstruction).
- [COLMAP 4.2.1 source](https://github.com/colmap/colmap/tree/4.2.1/src): `colmap/feature/sift.{h,cc}`,
  `colmap/feature/extractor.cc`, `colmap/sensor/bitmap.cc`, `colmap/controllers/feature_extraction.cc`,
  `colmap/controllers/image_reader.cc`, `colmap/estimators/bundle_adjustment.h`,
  `colmap/estimators/bundle_adjustment_ceres.{h,cc}`, `colmap/estimators/bundle_adjustment_caspar.cc`,
  `colmap/controllers/incremental_pipeline.cc`, `thirdparty/CMakeLists.txt`,
  `thirdparty/Symforce-Caspar/`.
- [Caspar's README in SymForce](https://github.com/symforce-org/symforce/blob/main/symforce/caspar/README.md).
- [kryuchenko/colmap-metal, METAL.md](https://github.com/kryuchenko/colmap-metal/blob/metal-main/METAL.md);
  [byplay-io/colmap-metal](https://github.com/byplay-io/colmap-metal);
  [SIFTMetal](https://github.com/lukevanin/SIFTMetal).
- [VLFeat SIFT](https://www.vlfeat.org/api/sift.html); D. Lowe,
  [Distinctive Image Features from Scale-Invariant Keypoints](https://www.cs.ubc.ca/~lowe/papers/ijcv04.pdf), 2004.
- [Ceres Solver, `Solver::Options`](http://ceres-solver.org/nnls_solving.html)
  (`sparse_linear_algebra_library_type`); [metal-cpp](https://developer.apple.com/metal/cpp/);
  [MLX](https://github.com/ml-explore/mlx).
- Measured on this Mac on 2026-12-22: the M4 Pro's `MTLDevice` limits (32,768 bytes of threadgroup
  memory, 1024 threads per threadgroup, SIMD width 32); a probe kernel using `atomic_float`, `simd_sum`,
  `simd_ballot`, `simd_shuffle_up` and `simd_prefix_exclusive_sum` compiles; static shared memory summed
  over the 237 generated kernels; `otool -L` on Homebrew's `libceres`.
- Stage times: `DECISIONS.md`, 2026-12-22 (loop pairs; mapper options).
