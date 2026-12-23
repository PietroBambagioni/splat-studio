# Work of others in this trainer

Both under the Apache License 2.0 (`LICENSE-Apache-2.0.txt`). None of their files is here: the code was written anew in Swift
and Metal, following theirs.

- **InstantGS**, https://github.com/jonggul2/InstantGS (3badeb6), arXiv 2612.29510: the training recipe, with its settings
  and schedule (`Recipe.swift`), density control (`Density.swift`), the maps of detail (`StructureTensor.swift`) and the
  formulas of the rasterizer, the loss and the optimizer (`Kernels.metal`). What differs is in `DECISIONS.md`, 2026-12-23.
- **msplat**, https://github.com/rayanht/msplat (1.1.4): binning into tiles with a sort in each (`Kernels.metal`).
