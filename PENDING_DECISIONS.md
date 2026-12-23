# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-23: An archive format for trained splats
Pietro asked whether the outputs can have one. A trained PLY takes 248 bytes a splat, 430-730 MB a scene, and a Brush run by steps keeps six of them.

**Measured** on the InstantGS High models of IMG_2006 (1.74 M splats) and IMG_2065 (2.94 M): each format written by the `splat-transform` 3.13.1 that comes with SuperSplat, turned back into a PLY, drawn by Brush on the held-out photos.

| | IMG_2006 | PSNR | IMG_2065 | PSNR | Loses |
|---|---|---|---|---|---|
| PLY | 432 MB | 37.79 | 728 MB | 27.00 | - |
| PLY, bytes separated, xz | 310 MB | 37.79 | | | nothing |
| compressed PLY | 107 MB | 37.64 | 180 MB | 26.96 | 0.04-0.15 dB |
| **compressed PLY in an LZFSE archive** | **56 MB** | 37.64 | **114 MB** | 26.96 | 0.04-0.15 dB |
| SPZ 4 | 38 MB | 34.41 | 80 MB | | 3.4 dB |
| SOG 3, color error 2 | 32 MB | 37.26 | | | 0.5 dB |
| SOG 3 | 26 MB | 36.93 | 49 MB | 26.41 | 0.6-0.9 dB |

**Options**
- **A. An Apple Archive (`.aar`) for each run**, with `run.json`, `train.log` and the last splats as a compressed PLY. 6-8 times smaller, under 2 s to pack. macOS opens it with a double click and SuperSplat opens the PLY inside, so it can be read without our app. No new dependency: AppleArchive is part of macOS, and the compressed PLY needs a writer of our own in Swift.
- **B. SOG.** 15 times smaller, for sharing on the web rather than for keeping: it loses as much as training for half the time. It takes 30 s and needs Node in the app, or SuperSplat's own export, which the Editor tab already has.
- **C. Only the last PLY of each run**, as our trainer already leaves it. Nothing is lost; a Brush run by steps goes from 2.4 GB to 0.5.

Recommendation: **C for every run and A on request** ("Archive" on a run, which then removes its PLY after reading the archive back; "Restore" writes the PLY again). For A the original PLY is gone: what comes back is the compressed one.

**Not in the proposal:** removing `frames/`, `colmap/` and `dataset/` of a project. They are the larger part of it (5 GB of 7.7 on IMG_2065), but they come back only from the source video, and the `source/` of today's IMG_2065 projects has none: empty, or a file of zeros of the right size.

**What needs a yes:** the new file in `runs/`, and that archiving removes the PLY.

**Sources:** [PlayCanvas on splat formats](https://developer.playcanvas.com/user-manual/gaussian-splatting/formats/), [on its compressed PLY](https://blog.playcanvas.com/compressing-gaussian-splats/), [SOG](https://developer.playcanvas.com/user-manual/gaussian-splatting/formats/sog/), [SPZ](https://raw.githubusercontent.com/nianticlabs/spz/main/README.md).
