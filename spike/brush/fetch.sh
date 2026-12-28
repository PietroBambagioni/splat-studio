#!/bin/zsh
# Downloads the source of Brush d43bd1e and of everything it depends on (1 GB) into
# spike/tools/brush-main-d43bd1e, the offline copy that build.sh starts from. Needed once in a new clone; needs Rust.
set -euo pipefail
here=${0:A:h}
copy=$here/../tools/brush-main-d43bd1e
[[ ! -e $copy ]] || { echo "$copy is already there"; exit 1 }
partial=$copy.partial  # So that a download cut short is not taken for the copy.
rm -rf $partial
git init -q $partial/source
cd $partial/source
git fetch -q --depth 1 https://github.com/ArthurBrussee/brush.git d43bd1e6b232c4d85112bdf7ad1c317b3973915e
git checkout -q FETCH_HEAD
rm -rf .git
mkdir -p .cargo
# The versions and commits of Cargo.lock. It prints the configuration that makes cargo use the copies (not with
# --quiet), which takes the place of Brush's own, only for the web.
cargo vendor --locked --versioned-dirs ../vendor > .cargo/config.toml
mv $partial $copy
