#!/bin/zsh
# Builds the changed Brush: the offline copy of d43bd1e in spike/tools/brush-main-d43bd1e (its source and every
# dependency) with brush.patch, and its Metal runtime, the vendored cubecl-metal, with cubecl-metal.patch. The trainer
# ends in spike/tools/brush-d43bd1e-fast/brush-cli. It needs Rust and no network; 3 minutes on all cores.
#
#     spike/brush/build.sh                         # BRUSH_ORIGINAL=<folder> takes the offline copy from there
set -euo pipefail
here=${0:A:h}
tools=$here/../tools
original=${BRUSH_ORIGINAL:-$tools/brush-main-d43bd1e}
original=${original:A}  # Not in one expansion: zsh would garble the dashes of the default.
[[ -d $original/source && -d $original/vendor ]] || { echo "no offline copy of Brush in $original"; exit 1 }
work=$tools/brush-d43bd1e-fast
rm -rf $work/source && mkdir -p $work && work=${work:A}

# Without the build products and the repository of the original, if it has them.
rsync -a --exclude target --exclude .git $original/source/ $work/source/
mkdir -p $work/source/patches
cp -R $original/vendor/cubecl-metal-0.12.0-pre.2 $work/source/patches/cubecl-metal
rm -f $work/source/patches/cubecl-metal/.cargo-checksum.json
patch -s -p1 -d $work/source < $here/brush.patch
patch -s -p1 -d $work/source/patches/cubecl-metal < $here/cubecl-metal.patch
sed -i '' "s|^directory = .*|directory = \"$original/vendor\"|" $work/source/.cargo/config.toml

cd $work/source
export SOURCE_DATE_EPOCH=1797800000  # Else turso_core builds again at every commit of the repository around it.
cargo build --release --locked --offline -p brush-cli
cp target/release/brush-cli $work/brush-cli
$work/brush-cli --version
shasum -a 256 $work/brush-cli
