#!/bin/zsh
# Builds the COLMAP the app ships: COLMAP 4.2.1 with a changed Ceres 2.2.0 inside, and a copy of every
# library it needs, in spike/tools/colmap-4.2.1-splat/colmap (bin/, lib/, licenses/). Xcode copies that
# folder into the app. Nothing in it refers to Homebrew, so upgrades there do not reach it. The result is
# kept in git as colmap-4.2.1-splat.tar.xz: install.sh extracts it, and this script is needed only to change
# it. Building again picks up the versions Homebrew has then; those that differ from libraries.txt are
# printed. Reasons and measurements: DECISIONS.md, 2026-12-22.
#
#     tools/colmap/build.sh          # 3 minutes on all cores; needs the packages Homebrew's colmap needs
set -euo pipefail
here=${0:A:h}
work=$here/../../spike/tools/colmap-4.2.1-splat
mkdir -p $work && work=${work:A}
# Without Anaconda in PATH: its glog and gflags would be found first.
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
export OpenMP_ROOT=/opt/homebrew/opt/libomp  # Homebrew does not link it where CMake looks.

if [[ ! -d $work/ceres ]]; then
  git clone -q --depth 1 --branch 2.2.0 https://github.com/ceres-solver/ceres-solver.git $work/ceres
  git -C $work/ceres apply $here/ceres-eigen5.patch $here/ceres-schur.patch
fi
if [[ ! -d $work/source ]]; then
  git clone -q --depth 1 --branch 4.2.1 https://github.com/colmap/colmap.git $work/source
  git -C $work/source apply $here/colmap.patch
fi

jobs=$(sysctl -n hw.ncpu)
common=(-DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH=/opt/homebrew -Wno-dev)
cmake -S $work/ceres -B $work/ceres-build $common -DBUILD_SHARED_LIBS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_BENCHMARKS=OFF \
  -DBUILD_TESTING=ON -DCMAKE_DISABLE_FIND_PACKAGE_TBB=ON -DCMAKE_INSTALL_PREFIX=$work/ceres-install
tests=(schur_eliminator_test schur_complement_solver_test implicit_schur_complement_test reorder_program_test)
cmake --build $work/ceres-build -j $jobs --target ceres $tests
for shared in 32 0 1 2; do  # Small problems take the path of large ones only with a low limit.
  for test in $tests; do
    CERES_MAX_SHARED_BLOCKS=$shared $work/ceres-build/bin/$test --test_srcdir=$work/ceres/data --gtest_brief=1
  done
done
cmake --install $work/ceres-build > /dev/null

cmake -S $work/source -B $work/build $common -DCeres_DIR=$work/ceres-install/lib/cmake/Ceres \
  -DGUI_ENABLED=OFF -DCUDA_ENABLED=OFF -DCGAL_ENABLED=OFF -DONNX_ENABLED=OFF -DDOWNLOAD_ENABLED=OFF -DTESTS_ENABLED=OFF \
  -DGIT_COMMIT_ID="4.2.1, Splat Studio" -DGIT_COMMIT_DATE=2026-12-22
cmake --build $work/build -j $jobs --target colmap_main

/usr/bin/python3 -I $here/bundle.py $work/build/src/colmap/exe/colmap $work/colmap $here/libraries.txt
# No file of Homebrew may be needed.
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny file-read* (subpath "/opt/homebrew"))' $work/colmap/bin/colmap version
/usr/bin/tar -C $work --no-mac-metadata --no-xattrs --uid 0 --gid 0 -cf - colmap | xz -T0 -6 > $here/colmap-4.2.1-splat.tar.xz
