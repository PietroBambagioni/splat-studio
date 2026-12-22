# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-22: Ship a changed Ceres, and stop the Metal bundle adjustment
Spikes C0 and C1 (`DECISIONS.md`) cut the mapper from 240 to 175 s on 1000 frames, from 31 to 17 s on 250
and from 44 to 32 s on truck, with the same cameras, by changing three things inside Ceres.

- **A. Our Ceres library in the app**, loaded by Homebrew's COLMAP in place of its own, for the mapper only.
  Ceres 2.2.0 (BSD-3) with a patch of about 500 changed lines, frozen like libjpeg-turbo. COLMAP stays
  Homebrew's. It links Homebrew's glog, gflags, SuiteSparse and METIS: if an upgrade breaks it, the step has
  to notice and go on with Homebrew's Ceres. `ToolIdentity` has to include the library.
- **B. Our own COLMAP build** with this Ceres inside. It could also speed up COLMAP's own part of the mapper
  (116 of the 175 s), and it means maintaining a COLMAP build.
- **C. Nothing.** The mapper stays as it is.

And part 2 of `METAL_PORT.md`, Caspar on Metal (C2-C5, 2-4 weeks): global bundle adjustment now takes 28 of the
175 s, so a Metal port of it could save at most those.

Recommendation: **A, and stop part 2 before C2.** A gives most of what part 2 promised for a fraction of the
work, without a fork of COLMAP or SymForce. It adds a dependency and changes a Verify criterion in `PLAN.md`
(C2), so it waits for Pietro.
