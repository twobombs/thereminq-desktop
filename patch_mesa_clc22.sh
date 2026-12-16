#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./patch_mesa_libclc22.sh          # builds tag 22.1.8.3 (tip of llvm_22)
#   ./patch_mesa_libclc22.sh llvm_22  # tracks the llvm_22 branch directly
#
# Tunables (env):
#   MESA_LIBCLC_REF=22.1.8.3
#   SKIP_GPU_VERIFY=0                 # 1 = skip runtime clinfo probe

MESA_LIBCLC_REF="${1:-${MESA_LIBCLC_REF:-22.1.8.3}}"
SKIP_GPU_VERIFY="${SKIP_GPU_VERIFY:-0}"
REPO_URL="https://gitlab.freedesktop.org/karolherbst/mesa-libclc.git"

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Run this script as root (or via sudo)." >&2
  exit 1
fi

WORKDIR="$(mktemp -d /tmp/mesa-libclc-22.XXXXXX)"
cleanup() {
  rm -rf "${WORKDIR}"
}
trap cleanup EXIT

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates \
  git \
  build-essential \
  cmake \
  ninja-build \
  python3 \
  clang-22 \
  llvm-22-dev \
  llvm-spirv-22 \
  spirv-tools

mkdir -p "${WORKDIR}/bin"
SPIRV_BIN="$(command -v llvm-spirv-22 || command -v /usr/lib/llvm-22/bin/llvm-spirv || command -v llvm-spirv || true)"
if [ -z "${SPIRV_BIN}" ]; then
  echo "ERROR: llvm-spirv binary not found." >&2
  exit 1
fi
ln -sf "${SPIRV_BIN}" "${WORKDIR}/bin/llvm-spirv"
export PATH="${WORKDIR}/bin:/usr/lib/llvm-22/bin:${PATH}"

git clone --depth 1 --branch "${MESA_LIBCLC_REF}" "${REPO_URL}" "${WORKDIR}/src"

cmake -S "${WORKDIR}/src" -B "${WORKDIR}/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_DIR="/usr/lib/llvm-22/lib/cmake/llvm" \
  -DLLVM_CONFIG="/usr/lib/llvm-22/bin/llvm-config" \
  -DLIBCLC_TARGETS_TO_BUILD="spirv-mesa3d-;spirv64-mesa3d-"

ninja -C "${WORKDIR}/build"

SPV32="$(find "${WORKDIR}/build" -name 'spirv-mesa3d-.spv' | head -n1 || true)"
SPV64="$(find "${WORKDIR}/build" -name 'spirv64-mesa3d-.spv' | head -n1 || true)"
if [ -z "${SPV32}" ] || [ -z "${SPV64}" ]; then
  echo "ERROR: Expected spirv-mesa3d-.spv and spirv64-mesa3d-.spv were not produced." >&2
  exit 1
fi

for target in /usr/lib/clc/spirv-mesa3d-.spv /usr/lib/clc/spirv64-mesa3d-.spv; do
  if [ -z "$(dpkg-divert --list "${target}")" ]; then
    dpkg-divert --local --rename --divert "${target}.ubuntu" --add "${target}"
  fi
done

cp -vf "${SPV32}" /usr/lib/clc/spirv-mesa3d-.spv
cp -vf "${SPV64}" /usr/lib/clc/spirv64-mesa3d-.spv

rm -rf /root/.cache/mesa_shader_cache* "${HOME}/.cache/mesa_shader_cache*"

echo "Installed patched mesa-libclc (${MESA_LIBCLC_REF}):"
ls -lh /usr/lib/clc/spirv-mesa3d-.spv /usr/lib/clc/spirv64-mesa3d-.spv

if [ "${SKIP_GPU_VERIFY}" != "1" ] && command -v clinfo >/dev/null 2>&1; then
  if compgen -G "/dev/dri/renderD*" >/dev/null; then
    RUSTICL_ENABLE=radeonsi clinfo -l
  else
    echo "Skipping clinfo verification: no /dev/dri/renderD* GPU device available in build environment."
  fi
fi
