# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## P3 (2026-12-10): LoopMap as a fallback for SfM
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
**Proposal:** keep LoopMap out of the product. It is 10-20× slower than COLMAP on this Mac, needs 30 GB and a 4.6 GB model, and trains 1 dB worse on a capture COLMAP handles. Its strength (every frame posed, no failure mode like the global mapper's flips) matters only for captures COLMAP cannot reconstruct, and since P5 none of ours fails. Revisit it as a fallback if a capture fails with the incremental mapper; the spike environment stays in `spike/tools/`.
**Recommendation:** not in the product for now.

## Waiting for you (not decisions)
- **M1 acceptance:** review the IMG_2006 groups in the frame grid. M1 passes if fewer than 13 of 250 groups need a correction (the "manual" counter counts frames: a swapped pair counts 2).
