# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-22: Our own COLMAP build with a Metal Caspar (to decide after spike C2)
Whether the app ships our own COLMAP 4.2.1 build with a Metal port of Caspar (SymForce, Apache-2.0;
metal-cpp, Apache-2.0) instead of Homebrew's. It would save 2-3 of the mapper's 5.9 min on 1000 frames
if C2's numbers hold, and it costs two forks (SymForce's generator, COLMAP) and a build to maintain.
Recommendation: decide with C2's numbers; C0-C2 are spikes and go on without waiting. The plan is in
`METAL_PORT.md`.

## 2026-12-22: Matching and geometric verification on Metal
**Asked by Pietro.** The plan, with its measurements, steps, checks and risks, is in `METAL_MATCHING.md`.
1. Whether the work enters `PLAN.md` as a follow-up of M2, with the checks of its steps as Verify criteria.
   Recommendation: yes. The fused matching kernel takes the matching of 1000 frames from about 4.5 to 2.1 min
   with identical matches.
2. How verification gets faster (4.1 min on 1000 frames today). **A:** `--TwoViewGeometry.max_num_trials 2000`,
   one line: 71 s. **B:** a Metal filter that drops the pairs without a common geometry before COLMAP verifies
   the rest as now: about 45 s, new code in StudioCore, no change to COLMAP or to on-disk formats. **C:** a full
   port that replaces `geometric_verifier`: under a minute more at best, for three double-precision
   estimators to rewrite in float32. Recommendation: **A now**; **B** after matching if large photo sets matter
   (every pair of 1000 images: about 2 min instead of 30 with A and 2 hours today).

`SfMStep`'s version goes up, as it does for SIFT (S4 of `METAL_PORT.md`): released together, projects recompute
their SfM once.
