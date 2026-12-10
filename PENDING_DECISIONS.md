# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## P3 (2026-12-10): LoopMap as a fallback for SfM
**Context:** [LoopMap](https://arxiv.org/abs/2612.10865) (Meta and CMU, 7 Dec 2026) estimates poses by looping the VGGT-Ω feedforward transformer until its tokens settle. It beats COLMAP and GLOMAP on pose accuracy across 23 datasets, most on hard view graphs and long sequences. For 3DGS on SMERF, though, COLMAP's cameras still train better (26.20 vs 25.62 dB PSNR). Plain PyTorch (no CUDA kernels, CPU documented, MPS not mentioned), 1B parameters (4.3 GB of weights), input at 512 px on the long side, 13 GB and 279 s for 500 frames on an H200 with offload. FAIR Noncommercial Research license, fine for a personal tool. Weights gated on Hugging Face. [Code](https://github.com/facebookresearch/loopmap), [weights](https://huggingface.co/facebook/loopmap).
**Needs now:** accept the license on the Hugging Face page and run `hf auth login`, so the weights can be downloaded for a spike.
**Proposal:** a spike in `spike/` (own uv environment): LoopMap on the 250 IMG_2006 frames on MPS. Measure time and memory; compare its poses with COLMAP's `global_mapper` (rotation and translation error after alignment) and train Brush on both. Whether it enters the product (PyTorch and a 4.3 GB model as a dependency, as a fallback when COLMAP fails or as an initializer) is decided after the numbers.
**Recommendation:** run the spike; no product decision before it.

## P5 (2026-12-10): Mapper by source type, and an M2 check that catches wrong poses
**Context:** M2's registration criterion passed on both reference datasets, but the geometry was wrong in two cases. Each run was compared with a reference model after a robust similarity alignment (fit on random triples, keeping the fit most cameras agree with):

| Data | Matching | Mapper | Result |
|---|---|---|---|
| Truck, 251 photos | exhaustive (GPU) | global | 251/251 registered, ~80-92 cameras flipped by 180° (the two sides of the truck look alike); Brush 19.8-20.8 dB vs 26.19 dB in M0 (Brush `main`, authors' preprocessing) |
| Truck | sequential | global | 251/251, ~100 cameras flipped |
| Truck | exhaustive (same matches) | incremental (`colmap mapper`) | 251/251 in one model, all agreeing with the 3DGS authors' model (median 0.07°); mapping 97 s instead of 57 s; Brush 26.1 dB (worst view 22.7) |
| IMG_2006, 250 frames | sequential | global | 247/250, Brush 36.9 dB (the reference for the rows below) |
| IMG_2006 | exhaustive (GPU) | global | 247/250, frames ~300-500 misplaced by 50° (false loop closure); Brush 32.3 dB |
| IMG_2006 | exhaustive | incremental | no fold, but split into 217 + 28 images |
| IMG_2006 | sequential | incremental | no fold, but split into 173 + 41 + 24 images |

The global mapper fails on symmetric scenes through rotation averaging, a failure its authors name. The incremental mapper is more robust to wrong pairs but splits video captures, as it did in M0.
**Proposal:**
1. Video (any video source): sequential matching and the global mapper, as now. Photos only: exhaustive GPU matching and the incremental mapper. Mixed projects: as video for now. This deviates from `PLAN.md` ("then `global_mapper`").
2. Add to M2's Verify: "on truck, at least 95% of cameras within 1° and 1% of the scene radius of the 3DGS authors' model after alignment, and Brush within 0.5 dB of the M0 result", next to the registration criterion that missed both failures. The check becomes a test like `RealSfMCheck`.
**Alternatives:** filtering doppelganger pairs with a learned classifier (Doppelgangers++, the fix the GLOMAP authors point to) means a new model dependency; LoopMap (P3) claims robustness on hard view graphs and would be measured on these same cases; running both mappers and keeping the more consistent model doubles the mapping time and needs a consistency rule.
**Recommendation:** 1 and 2. Brush on the incremental truck model confirms it: 26.06 dB, against 26.19 dB for Brush `main` in M0 on the authors' own preprocessing (same trainer, steps and split; our images and cameras differ, so the comparison is indicative).
**Sources:** [GLOMAP paper: failures come from symmetric structures in rotation averaging](https://arxiv.org/html/2407.20219v2), [COLMAP FAQ: global mapper less robust to matching outliers](https://colmap.github.io/faq.html), [Doppelgangers](https://arxiv.org/pdf/2309.02420).

## Waiting for you (not decisions)
- **M1 acceptance:** review the IMG_2006 groups in the frame grid. M1 passes if fewer than 13 of 250 groups need a correction (the "manual" counter counts frames: a swapped pair counts 2).
