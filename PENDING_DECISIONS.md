# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-22: Stop the Metal bundle adjustment
Part 2 of `METAL_PORT.md`, Caspar on Metal (C2-C5, 2-4 weeks). After the changes inside Ceres (`DECISIONS.md`,
C0 and C1), global bundle adjustment takes 28 s of the mapper on 1000 frames, so a Metal port of it could save
at most those, at the price of a fork of SymForce.

Recommendation: **stop part 2 before C2.** It removes two Verify criteria from `PLAN.md` (C2 and C4), so it
waits for Pietro.
