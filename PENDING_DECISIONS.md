# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## P3 (2026-12-10): LoopMap as a fallback for SfM
**Context:** [LoopMap](https://arxiv.org/abs/2612.10865) (Meta and CMU, 7 Dec 2026) estimates poses by looping the VGGT-Ω feedforward transformer until its tokens settle. It beats COLMAP and GLOMAP on pose accuracy across 23 datasets, most on hard view graphs and long sequences. For 3DGS on SMERF, though, COLMAP's cameras still train better (26.20 vs 25.62 dB PSNR). Plain PyTorch (no CUDA kernels, CPU documented, MPS not mentioned), 1B parameters (4.3 GB of weights), input at 512 px on the long side, 13 GB and 279 s for 500 frames on an H200 with offload. FAIR Noncommercial Research license, fine for a personal tool. Weights gated on Hugging Face. [Code](https://github.com/facebookresearch/loopmap), [weights](https://huggingface.co/facebook/loopmap).
**Needs now:** `hf auth login` in Terminal (the license was accepted on 2026-12-10). Ready meanwhile: the code (`c9000a8`) in `spike/tools/loopmap` with its own uv environment (PyTorch 2.15). With random weights it runs on MPS without CPU fallback: 8 views at 512×288, 2 loops, 18 s and 6.2 GiB, with Brush training on the same GPU.
**Proposal:** a spike in `spike/` (own uv environment): LoopMap on the 250 IMG_2006 frames on MPS. Measure time and memory; compare its poses with COLMAP's `global_mapper` (rotation and translation error after alignment) and train Brush on both. Whether it enters the product (PyTorch and a 4.3 GB model as a dependency, as a fallback when COLMAP fails or as an initializer) is decided after the numbers.
**Recommendation:** run the spike; no product decision before it.

## Waiting for you (not decisions)
- **M1 acceptance:** review the IMG_2006 groups in the frame grid. M1 passes if fewer than 13 of 250 groups need a correction (the "manual" counter counts frames: a swapped pair counts 2).
