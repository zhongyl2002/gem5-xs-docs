#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
OUT_DIR="${ROOT_DIR}/toHost"
DIST_DIR="${ROOT_DIR}/dist"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
ARCHIVE_NAME="gem5-xs-apu-portable-${STAMP}.tar.gz"
ARCHIVE_PATH="${DIST_DIR}/${ARCHIVE_NAME}"
FULL_PREPARE=0

usage() {
  cat <<'EOF'
Usage: package_apu_toHost.sh [--overwrite|--full-prepare]

Checks performed before packaging:
  1. Project-specific inputs in the repo, including:
     - build/RISCV/gem5.opt
     - ext/dramsim3/DRAMsim3/libdramsim3.so
     - ext/dramsim3/xiangshan_configs
     - configs/apu/xiangshan_apu.py
     - configs/apu/neuron_latency.json
     - nexus-am/apps/apuCov/build/apuCov-rvne-xs.bin
  2. Bundled runtime dependencies already present in toHost/, including:
     - toHost/python/lib/python3.10/
     - toHost/lib64/
     - toHost/lib/
  3. Base files already present in toHost/:
     - toHost/README.md
     - toHost/run.sh
     - toHost/run_apu_sim.sh

Default mode:
  Validate that an existing toHost bundle already contains the required
  packaged contents, then only refresh toHost/build/RISCV/gem5.opt.

Overwrite/full-prepare mode:
  Refresh the full project-derived contents in toHost and rebuild the runtime
  libraries collected from gem5.opt. Existing toHost-only base files such as
  README.md, run scripts, and the embedded python tree are validated, not
  recreated.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --overwrite|--full-prepare)
      FULL_PREPARE=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown argument: %s\n\n' "$arg" >&2
      usage >&2
      exit 1
      ;;
  esac
done

report_missing_paths() {
  local title="$1"
  shift

  if [ "$#" -eq 0 ]; then
    return
  fi

  printf '%s\n' "$title" >&2
  printf 'Expected entries:\n' >&2
  printf '  - %s\n' "$@" >&2
  exit 1
}

check_required_paths() {
  local base_dir="$1"
  local heading="$2"
  shift 2

  local rel
  local missing=()
  for rel in "$@"; do
    if [ ! -e "${base_dir}/${rel}" ]; then
      missing+=("${rel} -> ${base_dir}/${rel}")
    fi
  done

  report_missing_paths "$heading" "${missing[@]}"
}

copy_runtime_libraries() {
  python3 - "$1" "$2" "$3" <<'PY'
import os
import shutil
import subprocess
import sys

binary, lib_dir, lib64_dir = sys.argv[1:4]
os.makedirs(lib_dir, exist_ok=True)
os.makedirs(lib64_dir, exist_ok=True)

output = subprocess.check_output(["ldd", binary], text=True)
seen = set()

for raw in output.splitlines():
    line = raw.strip()
    if not line or line.startswith("linux-vdso"):
        continue

    path = None
    target_dir = lib_dir

    if "=>" in line:
        _, rhs = line.split("=>", 1)
        candidate = rhs.strip().split()[0]
        if os.path.isabs(candidate):
            path = candidate
    else:
        candidate = line.split()[0]
        if os.path.isabs(candidate):
            path = candidate
            if os.path.basename(candidate).startswith("ld-linux"):
                target_dir = lib64_dir

    if not path:
        continue

    real = os.path.realpath(path)
    if real in seen:
        continue
    seen.add(real)

    target = os.path.join(target_dir, os.path.basename(path))
    shutil.copy2(real, target)
PY
}

PROJECT_REQUIRED=(
  "build/RISCV/gem5.opt"
  "ext/dramsim3/DRAMsim3/libdramsim3.so"
  "ext/dramsim3/xiangshan_configs"
  "configs/apu/xiangshan_apu.py"
  "configs/apu/neuron_latency.json"
  "nexus-am/apps/apuCov/build/apuCov-rvne-xs.bin"
)

BUNDLED_RUNTIME_REQUIRED=(
  "python/lib/python3.10/encodings/__init__.py"
  "python/lib/python3.10/lib-dynload"
  "lib64/ld-linux-x86-64.so.2"
  "lib/libc.so.6"
  "lib/libdramsim3.so"
  "lib/libexpat.so.1"
  "lib/libgcc_s.so.1"
  "lib/liblzma.so.5"
  "lib/libm.so.6"
  "lib/libprotobuf.so.23"
  "lib/libpython3.10.so.1.0"
  "lib/libsqlite3.so.0"
  "lib/libstdc++.so.6"
  "lib/libtcmalloc.so.4"
  "lib/libunwind.so.8"
  "lib/libz.so.1"
  "lib/libzstd.so.1"
)

HOST_TOOL_REQUIRED=(
  bash
  python3
  ldd
  tar
  cp
  chmod
  rm
  mkdir
  date
)

TOHOST_BASE_REQUIRED=(
  "README.md"
  "run.sh"
  "run_apu_sim.sh"
  "python/lib/python3.10/encodings/__init__.py"
)

TOHOST_INCREMENTAL_REQUIRED=(
  "README.md"
  "run.sh"
  "run_apu_sim.sh"
  "python/lib/python3.10/encodings/__init__.py"
  "configs/apu/xiangshan_apu.py"
  "configs/apu/neuron_latency.json"
  "ext/dramsim3/DRAMsim3/libdramsim3.so"
  "ext/dramsim3/xiangshan_configs"
  "nexus-am/apps/apuCov/build/apuCov-rvne-xs.bin"
  "lib64/ld-linux-x86-64.so.2"
)

check_required_paths "${ROOT_DIR}" 'Missing required project-specific dependencies.' "${PROJECT_REQUIRED[@]}"
check_required_paths "${OUT_DIR}" 'Missing required bundled runtime dependencies in toHost.' \
  "${BUNDLED_RUNTIME_REQUIRED[@]}"
check_required_paths "${OUT_DIR}" 'Missing required base files in toHost.' "${TOHOST_BASE_REQUIRED[@]}"

local_missing_tools=()
for tool_name in "${HOST_TOOL_REQUIRED[@]}"; do
  if ! command -v "${tool_name}" >/dev/null 2>&1; then
    local_missing_tools+=("${tool_name} -> command -v ${tool_name}")
  fi
done
report_missing_paths 'Missing required host-side tools used by this script.' "${local_missing_tools[@]}"

if [ "${FULL_PREPARE}" -eq 0 ]; then
  check_required_paths "${OUT_DIR}" \
    'Missing required packaged contents in toHost. Re-run with --overwrite to rebuild the full bundle.' \
    "${TOHOST_INCREMENTAL_REQUIRED[@]}"
fi

mkdir -p "${OUT_DIR}/build/RISCV"
mkdir -p "${DIST_DIR}"
cp "${ROOT_DIR}/build/RISCV/gem5.opt" "${OUT_DIR}/build/RISCV/gem5.opt"

if [ "${FULL_PREPARE}" -eq 1 ]; then
  rm -rf "${OUT_DIR}/configs"
  rm -rf "${OUT_DIR}/ext/dramsim3/DRAMsim3"
  rm -rf "${OUT_DIR}/ext/dramsim3/xiangshan_configs"
  rm -rf "${OUT_DIR}/nexus-am/apps/apuCov"
  rm -rf "${OUT_DIR}/lib"
  rm -rf "${OUT_DIR}/lib64"

  mkdir -p "${OUT_DIR}/ext/dramsim3"
  mkdir -p "${OUT_DIR}/nexus-am/apps"

  cp -a "${ROOT_DIR}/configs" "${OUT_DIR}/configs"
  cp -a "${ROOT_DIR}/ext/dramsim3/DRAMsim3" "${OUT_DIR}/ext/dramsim3/DRAMsim3"
  cp -a "${ROOT_DIR}/ext/dramsim3/xiangshan_configs" "${OUT_DIR}/ext/dramsim3/xiangshan_configs"
  cp -a "${ROOT_DIR}/nexus-am/apps/apuCov" "${OUT_DIR}/nexus-am/apps/apuCov"

  copy_runtime_libraries \
    "${ROOT_DIR}/build/RISCV/gem5.opt" \
    "${OUT_DIR}/lib" \
    "${OUT_DIR}/lib64"
fi

chmod +x "${OUT_DIR}/run.sh" "${OUT_DIR}/run_apu_sim.sh"
tar -czf "${ARCHIVE_PATH}" -C "${ROOT_DIR}" toHost

if [ "${FULL_PREPARE}" -eq 1 ]; then
  printf 'Full project-derived toHost contents refreshed at: %s\n' "${OUT_DIR}"
else
  printf 'Incremental bundle update completed; refreshed only: %s\n' \
    "${OUT_DIR}/build/RISCV/gem5.opt"
fi
printf 'Archive created at: %s\n' "${ARCHIVE_PATH}"
