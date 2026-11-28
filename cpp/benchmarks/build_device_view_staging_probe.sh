#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES.
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
readonly work=${1:?Prepared work directory}
readonly thread=${2:?Owner thread}
readonly root=${3:?New output directory}
readonly source=$(cd "$(dirname "$0")/../.." && pwd)
readonly sdk="$work/native-concat"
python3 - "$work" "$thread" <<'PY'
import json,pathlib,sys
w=pathlib.Path(sys.argv[1])
assert json.loads((w/'evidence/owner.json').read_text())['thread_id']==sys.argv[2]
for area in ('code-profile','data-path-trace'):
 assert all(json.loads(p.read_text())['status'] not in ('running','starting') for p in (w/area).glob('*/state.json'))
PY
[[ -z $(nvidia-smi --query-compute-apps=pid --format=csv,noheader) ]]
[[ -z $(git -C "$source" status --porcelain) ]]
mkdir "$root"
exec > >(tee "$root/build.log") 2>&1
trap 'code=$?; printf "%s\n" "$code" > "$root/build.exit"' EXIT
git -C "$source" rev-parse HEAD > "$root/source-revision.txt"
common=(-std=c++20 -O3 -DNDEBUG --extended-lambda --expt-relaxed-constexpr \
  --default-stream per-thread -DCUDA_API_PER_THREAD_DEFAULT_STREAM=1 \
  -DCUDF_USE_PER_THREAD_DEFAULT_STREAM=1 -arch=sm_120 -ccbin g++-12 \
  -I"$sdk/include" -I"$source/cpp/include" -I"$source/cpp/src" \
  -I"$sdk/CCCL/libcudacxx/include" -I"$sdk/CCCL/thrust" -I"$sdk/CCCL/cub" \
  -I"$sdk/rmm/cpp/include" -I"$sdk/nvtx3/c/include" \
  -I"$sdk/rapids_logger/include" -I"$sdk/spdlog/include")
/usr/local/cuda-13.1/bin/nvcc "${common[@]}" \
  "$source/cpp/benchmarks/device_view_staging_probe.cu" \
  "$source/cpp/src/table/table_device_view.cu" \
  "$source/cpp/src/column/column_device_view.cu" \
  -L"$sdk/lib" -lcudf -Xlinker -rpath -Xlinker "$sdk/lib" \
  -Xlinker -z -Xlinker defs -ldl -lpthread -o "$root/device-view-probe"
sha256sum "$root/device-view-probe" "$sdk/lib/libcudf.so" > "$root/artifacts.sha256"
export LIBCUDF_PINNED_POOL_SIZE=67108864 LIBCUDF_PINNED_POOL_MAX_SIZE=67108864
export CUDA_VISIBLE_DEVICES
CUDA_VISIBLE_DEVICES=$(nvidia-smi --id=0 --query-gpu=uuid --format=csv,noheader)
for mode in control isolated; do
  for scope in views reuse; do
    LIBCUDF_DEVICE_VIEW_STAGING="$mode" "$root/device-view-probe" "$scope" \
      2>&1 | tee "$root/$mode-$scope.log"
  done
done
mkdir -p "$root/unsafe/utilities"
python3 - "$source" "$root" <<'PY'
import pathlib,sys
source,root=map(pathlib.Path,sys.argv[1:])
text=(source/'cpp/src/utilities/device_view_staging.hpp').read_text()
guard='cudf::detail::sync_stream(allocation);'
assert text.count(guard)==1
(root/'unsafe/utilities/device_view_staging.hpp').write_text(text.replace(guard,''))
PY
/usr/local/cuda-13.1/bin/nvcc -I"$root/unsafe" "${common[@]}" \
  "$source/cpp/benchmarks/device_view_staging_probe.cu" \
  -L"$sdk/lib" -lcudf -Xlinker -rpath -Xlinker "$sdk/lib" \
  -Xlinker -z -Xlinker defs -ldl -lpthread -o "$root/unsafe-reuse-probe"
set +e
LIBCUDF_DEVICE_VIEW_STAGING=isolated "$root/unsafe-reuse-probe" reuse \
  > "$root/unsafe-reuse.log" 2>&1
readonly mutation_status=$?
set -e
[[ $mutation_status == 1 ]]
grep -q 'DEVICE_VIEW_REUSE_GUARD: pending H2D storage reused early' "$root/unsafe-reuse.log"
printf '%s\n' 'UNSAFE_REUSE_MUTATION_REJECTED'
sha256sum "$root/unsafe-reuse-probe" "$root/unsafe/utilities/device_view_staging.hpp" \
  >> "$root/artifacts.sha256"
