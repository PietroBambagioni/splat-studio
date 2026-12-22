#!/bin/zsh
# Builds Ceres 2.2.0 with schur-elimination.patch into spike/tools/ceres-2.2.0-spike and runs its tests of
# the Schur code. Homebrew's COLMAP takes the library in place of its own:
#
#     DYLD_LIBRARY_PATH=<repo>/spike/tools/ceres-2.2.0-spike/cmake-out/lib CERES_SPIKE="accelerate order log" \
#         colmap mapper ... --Mapper.ba_min_num_residuals_for_cpu_multi_threading 3000
#
# CERES_SPIKE turns on the parts: `accelerate` (Apple's sparse solver instead of SuiteSparse), `order`
# (eliminate exactly the 3D points), `log` (one line per solve on stderr). The new elimination is always on.
# Programs under /usr/bin, such as env and nice, drop DYLD_ variables: export them from the shell instead.
set -euo pipefail
here=${0:A:h}
source_dir=$here/../tools/ceres-2.2.0-spike
if [[ ! -d $source_dir ]]; then
  git clone -q --depth 1 --branch 2.2.0 https://github.com/ceres-solver/ceres-solver.git $source_dir
  # Homebrew's two patches for Eigen 5, then ours.
  formula=https://raw.githubusercontent.com/Homebrew/homebrew-core/HEAD/Formula/c/ceres-solver.rb
  curl -sf $formula | sed '1,/^__END__$/d' | git -C $source_dir apply
  curl -sfL "https://github.com/ceres-solver/ceres-solver/commit/f9b7b6651b108136a16df44d91fb31735645f5a7.patch?full_index=1" \
    | git -C $source_dir apply
  git -C $source_dir apply $here/schur-elimination.patch
fi
# Anaconda's glog and gflags must not be found, hence the short PATH.
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
tests=(schur_eliminator_test schur_complement_solver_test implicit_schur_complement_test reorder_program_test)
cmake -S $source_dir -B $source_dir/cmake-out -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DBUILD_EXAMPLES=OFF \
  -DBUILD_BENCHMARKS=OFF -DBUILD_TESTING=ON -DCMAKE_DISABLE_FIND_PACKAGE_TBB=ON -DCMAKE_PREFIX_PATH=/opt/homebrew
cmake --build $source_dir/cmake-out -j 12 --target ceres $tests
for shared in 32 0 1 2; do  # Small problems take the other path only with a low limit of shared blocks.
  for test in $tests; do CERES_SPIKE_SHARED=$shared $source_dir/cmake-out/bin/$test --test_srcdir=$source_dir/data; done
done
