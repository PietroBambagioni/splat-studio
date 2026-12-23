# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-23: Put the new trainer in the app
Pietro has decided that the changed Brush (`exp/m3-fast-training`) and our own trainer (`exp/instantgs-metal`) go in together once ours is ready. It is ready as a prototype. What is left to decide:

**1. Which trainers the app has**
| | For | Against |
|---|---|---|
| A. Ours and the changed Brush, as decided | two fast trainers; the changed Brush needs less memory on short videos (4.2 GB against 10.5 on IMG_2006) | a patch of 7,700 lines to Brush and one of 470 to cubecl to carry along; two fast trainers with nearly the same results to explain in the Training view |
| B. Ours and the Brush the app ships today | no patches; Brush stays as a slow, well-tried alternative | the work on the changed Brush stays on its branch |

Recommendation: **B**. Ours is better on truck and IMG_2006 and on par on IMG_2065, at the same time (`DECISIONS.md`, 2026-12-23). The changed Brush can go in later if a video shows that ours fails.

**2. How ours runs**: as a separate program, like Brush (recommended), or as a library in the app. As a program, cancelling is SIGTERM, its 10-13 GB go back to the system when it ends, a crash does not take the app with it, and `ToolRunner` already does the rest. As a library it would only save the parsing of its lines.

**3. What the Training view offers**: trainer, and for ours a quality instead of a number of steps, chosen from the number of photos: Fast (x1, x2 above 400 photos: 1-2 minutes) and High (x3, x5 above 500 photos: 2.5-4.5 minutes). The thresholds rest on three scenes.

**What changes that needs a yes**
- `run.json`: an optional field for the trainer and one for the quality. Old runs, without them, stay Brush runs and still open.
- `PLAN.md`: the line that excludes a custom trainer.
- A new package in the product, with the notices of InstantGS and msplat (both Apache-2.0), whose recipe and tile sorting it uses.

**Steps**, on a new branch `feat/m3-own-trainer` from `main`, each with its check
1. The package moves from `spike/instantgs-metal` to `Trainer/`: its tests pass, those on the GPU too.
2. StudioCore starts either trainer and records which one: tests for the arguments, for the lines it reads, and for a `run.json` of today.
3. The Training view: checked in the running app, with captures of its window.
4. The program inside the app bundle: it starts from a copy of the app outside the repository.
5. From the app: IMG_2065 and IMG_2006 within 0.3 dB of the prototype, live preview, cancel, and the result open in the Editor tab.
6. A drone video, if there is one: none has been trained on so far.
