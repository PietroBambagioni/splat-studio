# Splat Studio

A native macOS app that turns iPhone videos and photos into 3D Gaussian splats: scenes made of millions of small
colored blobs that you can look at from any side. Everything runs on the Mac.

It is a personal tool, made for one user on an Apple Silicon Mac. It is not signed for distribution.

## What it does

1. **Frames.** Samples the videos at even intervals, converts HDR (HLG) to SDR and resizes photos.
2. **Blur.** Scores the sharpness and keeps the best frame of each group. A grid lets you change the choice.
3. **SfM** (structure from motion). Finds where each frame was taken from. Features, matching and geometric verification
   run on the GPU with our own Metal code, then COLMAP reconstructs the cameras.
4. **Undistort.** Writes the dataset that the trainers read.
5. **Training.** Learns the splats from the dataset, with a live preview. There are two trainers: our own, which follows
   the recipe of InstantGS on Metal, and a faster build of Brush.
6. **Editor.** SuperSplat, inside the app, to select, delete, crop, move and export.

A step runs again only if its input, its settings or its tool changed. Trainings can be archived 6 to 8 times smaller.

Measured on an M4 Pro, scored on photos left out of the training (one in 8):

| Scene | Photos | Trainer | Time | PSNR |
|---|---|---|---|---|
| a room, iPhone video of 76 s | 247 | InstantGS, High | 2 min 48 s | 37.8 dB |
| the same | 247 | Brush, Fast | 1 min 36 s | 36.8 dB |
| a longer iPhone video | 986 | InstantGS, High | 4 min 48 s | 27.0 dB |

PSNR says how close a render is to the real photo. It compares trainings of the same scene, not different scenes.

## Requirements

- An Apple Silicon Mac with macOS 27. Developed on an M4 Pro with 48 GB; our trainer takes 10 to 13 GB.
- Xcode 27.2 with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).
- Rust, to build Brush, and Node 20.19 or newer, to build SuperSplat (`brew install rust node`).

## Build

The tools the app ships are not in git, except COLMAP. Prepare them once in a new clone:

```bash
tools/colmap/install.sh        # COLMAP, from the archive in this repository
tools/supersplat/install.sh    # SuperSplat: downloads and builds it
spike/brush/fetch.sh           # Brush: downloads the source and its dependencies, 1 GB
spike/brush/build.sh           # Brush: builds it, 3 to 5 minutes
```

Then build the app and open it:

```bash
xcodebuild -project App/SplatStudio.xcodeproj -scheme SplatStudio -derivedDataPath App/.build build
open App/.build/Build/Products/Debug/SplatStudio.app
```

## Use

1. **New Project** and choose a folder. Sources are copied into it.
2. **Import…** videos or photos, or drop them on the window.
3. **Run** takes them through the first four steps.
4. In the **Training** tab, choose a trainer and a quality, then **Train**.
5. Right-click a finished run and choose **Open in Editor**. **Save** keeps the result in the project.

For a good result, film while walking around the scene. Turning on the spot does not give COLMAP enough to work with.
Drone videos can be imported, but none has been trained on yet.

A project is a plain folder:

| Path | Contents |
|---|---|
| `project.json` | sources, settings and state of each step |
| `source/` | copies of the imported files |
| `frames/`, `blur/`, `colmap/`, `dataset/` | the output of the four steps |
| `runs/<date>/` | a training: settings, log and splats (`export_<step>.ply`) |
| `edits/` | splats saved from the editor |

## Code

| Folder | Contents |
|---|---|
| `App/` | the SwiftUI app |
| `StudioCore/` | Swift package: projects, pipeline, preview, editor |
| `Trainer/` | Swift package: our trainer, the `igs` program |
| `spike/` | the changes to Brush, prototypes and measurement scripts |
| `tools/` | scripts for COLMAP and SuperSplat |

```bash
cd StudioCore && swift test
cd Trainer && swift test
```

[PLAN.md](PLAN.md) has the architecture and the milestones, [DECISIONS.md](DECISIONS.md) the choices with their
measurements, and [CLAUDE.md](CLAUDE.md) the rules for AI agents that work on the code.

## Work of others

| Project | Used for | License |
|---|---|---|
| [COLMAP](https://github.com/colmap/colmap) 4.2.1, with [Ceres](https://github.com/ceres-solver/ceres-solver) 2.2.0 | camera reconstruction | BSD |
| [Brush](https://github.com/ArthurBrussee/brush) | training | Apache 2.0 |
| [InstantGS](https://github.com/jonggul2/InstantGS), [msplat](https://github.com/rayanht/msplat) | the methods our trainer follows ([notice](Trainer/NOTICE.md)) | Apache 2.0 |
| [SuperSplat](https://github.com/playcanvas/supersplat) 3.10.2 | editor | MIT |
| [MetalSplatter](https://github.com/scier/MetalSplatter) | preview | MIT |
| [libjpeg-turbo](https://github.com/libjpeg-turbo/libjpeg-turbo) 3.2.1 | reading JPEGs | [BSD, IJG, zlib](StudioCore/Vendor/libjpeg-turbo-LICENSE.md) |

COLMAP and Ceres are changed (`tools/colmap/*.patch`), and so is Brush (`spike/brush/*.patch`). The COLMAP archive also holds
the libraries it loads, with their licenses in its `licenses/` folder. Some of them, such as x264 and x265, are under the GPL.
