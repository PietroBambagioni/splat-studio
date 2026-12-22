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

## 2026-12-22: Which JPEG decoder feeds the Metal SIFT
COLMAP decodes JPEG with libjpeg-turbo, macOS with its own decoder in ImageIO. The two differ on about
10% of the grey pixels, by up to 10 levels, and no ImageIO option removes the difference. On identical
pixels our SIFT finds all but 1 of COLMAP's 577,667 keypoints on 100 IMG_2065 frames; on pixels from
ImageIO 6.1% of COLMAP's keypoints have none within 0.5 px, so the first S5 check (99%) cannot pass,
whatever the SIFT does. Neither decoder is more right than the other.

- **A. ImageIO, and the check measured on identical pixels.** The 99% of S5 is checked on images decoded
  by libjpeg-turbo (`RealSIFTCheck` on lossless PNGs); the other S5 checks (images, cameras, reprojection
  error, speed) run on JPEGs through ImageIO, as in the app. No dependency. On IMG_2006 the features from
  ImageIO's pixels give 247 images, 0.829 px and 245 of 247 cameras within 5°/5% of the model from COLMAP's
  features.
- **B. libjpeg-turbo in the app** (IJG and BSD licenses). Homebrew has it already, as a dependency of
  COLMAP. The checks stay as they are, and the app gets a C library to link, bundle and keep in step with
  COLMAP's.

Recommendation: **A**. The check is there to catch mistakes in our SIFT, which identical pixels do better,
and the poses are what the rest of the pipeline uses. It changes a Verify criterion in `PLAN.md`, so it
waits for Pietro. `SIFTExtractor` takes decoded pixels and does not depend on the answer; its file loader
uses ImageIO meanwhile.
