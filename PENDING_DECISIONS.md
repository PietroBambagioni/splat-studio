# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-22: SIFT extraction and bundle adjustment on Metal
**Asked by Pietro** after the mapper options: start with SIFT and Caspar. The plan, with its steps,
checks, risks and sources, is in `METAL_PORT.md`.
**To decide now:**
1. Whether the work enters `PLAN.md` as a follow-up of M2, with the S5, C2 and C4 checks of
   `METAL_PORT.md` as its Verify criteria.
2. How SIFT on Metal ships. **A:** our own Metal SIFT in StudioCore, a port of COLMAP's CPU path (VLFeat,
   BSD-2-Clause) after kryuchenko/colmap-metal (COLMAP's BSD license), writing into the COLMAP
   database; Homebrew's COLMAP stays. About a week, and it works like `GPUMatcher`. **B:** a COLMAP
   build with that fork's Metal extractor, shipped with the app: less code, but a COLMAP build to
   maintain for about 2 minutes per 1000 frames. Recommendation: **A**.

**To decide after spike C2:** whether the app ships our own COLMAP 4.2.1 build with a Metal port of
Caspar (SymForce, Apache-2.0; metal-cpp, Apache-2.0) instead of Homebrew's. It would save 2-3 of the
mapper's 5.9 min on 1000 frames if C2's numbers hold, and it costs two forks (SymForce's generator,
COLMAP) and a build to maintain. Recommendation: decide with C2's numbers; C0-C2 are spikes and start
without waiting.
