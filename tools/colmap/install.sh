#!/bin/zsh
# Puts the app's COLMAP in spike/tools/colmap-4.2.1-splat/colmap, where Xcode takes it from, and checks every
# file against libraries.txt. Needed once in a new clone, or if the folder is gone; needs nothing installed.
set -euo pipefail
here=${0:A:h}
work=$here/../../spike/tools/colmap-4.2.1-splat
mkdir -p $work
rm -rf $work/colmap
/usr/bin/tar -C $work -xf $here/colmap-4.2.1-splat.tar.xz
grep -v '^#' $here/libraries.txt | while read -r file package version digest; do
  print "$digest  $work/colmap/$file"
done | /usr/bin/shasum -a 256 --check --quiet
$work/colmap/bin/colmap version
