# Trainer

Trains Gaussian splats from a COLMAP dataset in 1 to 5 minutes, with the recipe of InstantGS on Metal. The app runs `igs` as
it runs Brush. What was measured, tried and discarded is in `DECISIONS.md`, 2026-12-23.

```bash
cd Trainer
swift test                                             # the GPU tests take 4 s
swift build -c release                                 # density control is 10 times slower in a debug build
.build/release/igs DATASET OUTPUT --standard           # igs alone lists the options
```

`DENSITY_SPEED=1 swift test -c release -Xswiftc -enable-testing --filter DensitySpeed` times the density events, with a
fingerprint of their output to compare before and after a change.
