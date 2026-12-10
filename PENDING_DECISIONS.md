# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## P6: what "every run reproducible from its saved config" means when Brush is not deterministic

**Context.** M3's second "Verify" criterion. `run.json` keeps every Brush argument (seed included),
the trainer's hash and the dataset fingerprint, and a rerun applies them exactly. But Brush on Metal
does not give the same splats twice: three 7k-step runs of IMG_2006 with the same `run.json`
settings (seed 42, every 8th image held out) scored 35.42, 35.11 and 35.25 dB PSNR, with SSIM
0.9579-0.9581, and the final PLYs differ byte for byte. `RealTrainingReproCheck` asks for 0.1 dB,
taken from the 0.025 dB between seeds 42 and 7 on truck at 30k steps in M0, and fails.

**Options.**

- **A. Measure the spread at the default 30k steps and set the tolerance from it.** Three 30k runs
  of IMG_2006 with the same settings (about 50 min of GPU). If they agree as closely as the truck
  seeds did, the criterion stands as written for the default settings, and the check runs at 30k.
  Costs the GPU time, and about 35 min each time the check is rerun.
- **B. Keep 7k steps and set the tolerance from these three runs** (e.g. 0.5 dB, about three times
  the standard deviation of 0.16 dB). No more GPU time now, but the tolerance rests on three samples
  at a point where training is still densifying.
- **C. Redefine the criterion as "same settings, same trainer, same dataset"** and document the
  score spread without checking it. Honest about what the app can promise, but no longer tests that
  a rerun reaches the same quality.

Making Brush deterministic is not an option: it would mean patching its GPU kernels.

**Recommendation: A.** The criterion is about the runs Pietro will actually make, which use the
default 30k steps, and truck suggests the spread shrinks there. If the 30k spread is still large,
fall back to C with the measured spread written down.
