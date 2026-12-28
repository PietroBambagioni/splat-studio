#!/bin/zsh
# Downloads SuperSplat v3.10.2 and builds it in spike/tools/supersplat-v3.10.2, where Xcode takes dist/ from.
# Needed once in a new clone; needs Node 20.19 or newer.
set -euo pipefail
here=${0:A:h}
folder=$here/../../spike/tools/supersplat-v3.10.2
[[ ! -e $folder ]] || { echo "$folder is already there"; exit 1 }
partial=$folder.partial  # So that a build cut short is not taken for SuperSplat.
rm -rf $partial
git init -q $partial
cd $partial
git fetch -q --depth 1 https://github.com/playcanvas/supersplat.git ad944eb8aca6eb0eff8c8e9f0e1848b269761b13
git checkout -q FETCH_HEAD
npm ci --ignore-scripts
npm run build
mv $partial $folder
