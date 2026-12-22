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
