# Instructions for AI agents

Read this file in full before touching the code. The plan, the milestones and the decisions already
settled are in `PLAN.md`; decisions taken while working are in `DECISIONS.md`; the ones waiting for
Pietro are in `PENDING_DECISIONS.md`.

## The project in five lines

Native macOS app that turns iPhone and drone videos into 3D Gaussian splats. Personal tool for one
user on an Apple Silicon Mac (M4 Pro, 48 GB).
1. **StudioCore** (SwiftPM package, no UI): project on disk, pipeline steps, frame extraction, blur, SfM.
2. **App** (SwiftUI, `App/`): projects, sources, pipeline, frame grid; later preview and editor.
3. **Trainer** (SwiftPM package, `Trainer/`): our own trainer in Swift and Metal; the app runs its program, `igs`.
4. **External tools**: COLMAP for SfM, a changed Brush as the other trainer, SuperSplat in a `WKWebView` for editing.

## Non-negotiable rules

1. **Talk to Pietro in Italian.** Code, comments, docs, commit messages and file names in English.
2. **Search the web before choosing a path.** Before picking a library, an algorithm, a tool, a file
   format or a UI pattern, look at what exists and how others solved it. Record the sources in the
   decision entry.
3. **Log every decision in `DECISIONS.md`**: alternatives discarded, parameters chosen from data,
   abandoned experiments, things removed, deviations from what was agreed. Anything the code alone
   does not explain. Format at the top of the file.
4. **Important decisions wait for Pietro.** Write them in `PENDING_DECISIONS.md` as a proposal (the
   options, the tradeoffs, your recommendation) and keep working on something that does not depend
   on them. When the answer arrives, move the entry to `DECISIONS.md` with the outcome. Important means:
   - a new external dependency, tool, model or language in the product, or a license to accept;
   - a change to on-disk formats (`project.json`, step outputs) or a breaking change to StudioCore's public API;
   - a change to the architecture, the milestones, the scope or a "Verify" criterion in `PLAN.md`;
   - anything irreversible or outward-facing: push, merge into `main`, deleting user data.

   Everything else (implementation within the plan, defaults, UI details, test tooling, experiments
   in `spike/`) is decided, logged and done.
5. **Other languages are welcome where they pay off**: a function that gets much faster or simpler,
   or a good feature only available in another language (Python models, Rust tools, Metal kernels).
   Adding one to the product is still an important decision; prototyping it in `spike/` is not.
6. **Tests first, then code.** A task is done when all tests pass. Never commit with failing tests.
7. **Check UI changes in the running app.** Build, launch, capture the Splat Studio window and look at
   it: a successful build says nothing about layout. Capture the app window only, never the whole screen.
8. **Do only the task at hand.** Problems noticed elsewhere go in the reply or in `DECISIONS.md`, not
   in an unrelated diff. No features, refactors or configurability nobody asked for.
9. **Captures are private.** Videos carry GPS metadata. Never upload frames, videos or project files to
   an external service. Captures and test projects live in `video/` (ignored by git).

## Commands

```bash
tools/colmap/install.sh                                       # new clone: the app's COLMAP, from git
tools/supersplat/install.sh                                   # new clone: the app's SuperSplat (Node, 1 minute, network)
spike/brush/fetch.sh && spike/brush/build.sh                  # new clone: the app's Brush (Rust, 3-5 minutes, network)
cd StudioCore && swift test                                   # StudioCore tests
cd Trainer && swift test                                      # our trainer; the GPU for 4 s
xcodebuild -project App/SplatStudio.xcodeproj -scheme SplatStudio \
  -derivedDataPath App/.build build                           # app, warnings must stay at zero
open App/.build/Build/Products/Debug/SplatStudio.app          # run it
cd spike && uv run python scripts/<script>.py                 # prototypes (uv only, never pip)
```

Run the tests without a pipe before committing (`swift test`, not `swift test | tail`): a pipe hides the
exit code.

Checks on real data are test suites that run only when their environment variables are set (they
need COLMAP, Brush or captures, and take seconds to minutes); the variables are documented above
each suite: `RealMediaChecks`, `RealColmapModelCheck`, `RealGPUMatcherCheck`, `RealSfMCheck`,
`RealSfMCancelCheck`, `RealBrushCheck`, `RealEditorCheck`, `RealColmapIdentityCheck`,
`RealLoopPairsCheck`, `RealSIFTCheck`, `RealTrainersCheck`, `RealArchiveCheck`. Use `-c release` for timings. Put their output in `video/`.
Those that run COLMAP take the one named by `STUDIOCORE_COLMAP`: use the app's,
`spike/tools/colmap-4.2.1-splat/colmap/bin/colmap`, not Homebrew's.

If `swift test` fails to spawn `metal` under `/var/run/com.apple.security.cryptexd/mnt/`, the Metal
Toolchain was mounted again under a new name while SwiftPM's cached build description still points to
the old one: delete `StudioCore/.build/out/Intermediates.noindex/XCBuildData`.

## Conventions

- Swift 6 with strict concurrency. The app target isolates to the main actor by default
  (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`): mark CPU-heavy functions `@concurrent nonisolated`.
- StudioCore steps implement `PipelineStep`; bump a step's `version` when its output changes.
- Vectorize image work with Accelerate (vImage, vDSP) or Metal; no per-pixel Swift loops on full frames.
- Python in `spike/` with uv and full type hints. On the GPU pick the device as cuda → mps → cpu.
- New files in `App/SplatStudio/` are picked up by the synchronized folder; never edit the `.pbxproj`
  to add files.

## Commits and branches

```
<area>: <what it does, imperative>  [M<milestone>]

<why, 1-3 lines if needed>
```

`area` is one of `core`, `app`, `spike`, `docs`. Example: `core: add COLMAP feature extraction step [M2]`.
End the message with the `Co-Authored-By` line given by the harness. One commit per working, tested task,
without asking (approved by Pietro on 2026-12-10).

Branches: `<type>/<description-in-kebab-case>`, `type` among `feat`, `fix`, `exp` (experiments), `docs`.
The name says what the branch contains, e.g. `feat/m2-colmap-runner`. Never push and never merge into
`main` without Pietro.

## Folders

| Folder | Contents | In git? |
|---|---|---|
| `StudioCore/` | SwiftPM package: project store, pipeline steps, imaging | yes |
| `Trainer/` | SwiftPM package of our own trainer; building the app builds it too | yes |
| `App/` | Xcode project and SwiftUI sources (`App/.build/` is the build output) | yes, except `.build/` |
| `spike/scripts/` | Prototypes and measurement scripts | yes |
| `tools/colmap/` | The COLMAP the app ships: archive, list of its libraries, patches, scripts; it is extracted or built in `spike/tools/colmap-4.2.1-splat/` | yes |
| `tools/supersplat/` | The script that downloads and builds the app's SuperSplat in `spike/tools/supersplat-v3.10.2/` | yes |
| `spike/data/`, `spike/runs/`, `spike/tools/`, `spike/target/` | Datasets, training runs, downloaded or built tools | **no** |
| `video/` | Captures and the test projects made from them | **no** |
