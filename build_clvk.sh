#!/usr/bin/env bash
# build_clvk.sh -- download, build, install, and clean up clvk (OpenCL 3.0 on Vulkan)
# as an ICD next to rusticl, on Ubuntu 26.04 (host or container).
#
# Result:
#   /usr/local/lib/clvk/libclvk.so        clvk (renamed, own SONAME)
#   /usr/local/lib/clvk/clspv             offline compiler (only if built)
#   /etc/OpenCL/vendors/clvk.icd          ICD registration
#   /etc/profile.d/clvk.sh                VK_DRIVER_FILES + CLVK env
#
# Tunables (env):
#   CLVK_REF=main            git branch/tag/commit of clvk
#   BUILD_ROOT=/tmp          parent directory for temporary source + build workspace
#   PREFIX=/usr/local/lib/clvk
#   RADV_JSON=               Vulkan ICD json to pin (auto: prefer /usr/local, i.e. own Mesa build)
#   JOBS=$(nproc)
#   SKIP_GPU_VERIFY=0        1 = skip runtime vulkaninfo/clinfo probe
set -euo pipefail

CLVK_REF="${CLVK_REF:-main}"
BUILD_ROOT="${BUILD_ROOT:-/tmp}"
PREFIX="${PREFIX:-/usr/local/lib/clvk}"
JOBS="${JOBS:-$(nproc)}"
SKIP_GPU_VERIFY="${SKIP_GPU_VERIFY:-0}"
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

log() { printf '\n==> %s\n' "$*"; }

mkdir -p "${BUILD_ROOT}"
WORKDIR="$(mktemp -d "${BUILD_ROOT}/clvk-build.XXXXXX")"
SRC_DIR="${WORKDIR}/src"
BUILD_DIR="${WORKDIR}/build"

cleanup() {
  cd /
  rm -rf "${WORKDIR}"
}
trap cleanup EXIT

# ---------------------------------------------------------------- deps
RUNTIME_DEPS=(
  ca-certificates
  libvulkan1
  vulkan-tools
  ocl-icd-libopencl1
  clinfo
)

BUILD_DEPS=(
  git
  cmake
  ninja-build
  python3
  g++
  lld
  patchelf
  libvulkan-dev
  ocl-icd-opencl-dev
)

log "Installing runtime + build dependencies"
$SUDO apt-get update
DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y --no-install-recommends "${RUNTIME_DEPS[@]}"

NEW_BUILD_DEPS=()
for pkg in "${BUILD_DEPS[@]}"; do
  status="$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)"
  if [ "${status}" != "install ok installed" ]; then
    NEW_BUILD_DEPS+=("${pkg}")
  fi
done

if [ "${#NEW_BUILD_DEPS[@]}" -gt 0 ]; then
  DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y --no-install-recommends "${NEW_BUILD_DEPS[@]}"
fi

# ---------------------------------------------------------------- source
log "Cloning clvk (${CLVK_REF}) into ${SRC_DIR}"
git clone https://github.com/kpet/clvk.git "${SRC_DIR}"
cd "${SRC_DIR}"
git checkout "${CLVK_REF}"
git submodule sync --recursive
git submodule update --init --recursive

log "Fetching LLVM for clspv (pinned by clspv itself)"
python3 ./external/clspv/utils/fetch_sources.py --deps llvm

# ---------------------------------------------------------------- build
log "Configuring (Release, Ninja, no LLVM backends, lld)"
cmake -S "${SRC_DIR}" -B "${BUILD_DIR}" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_TARGETS_TO_BUILD="" \
  -DLLVM_USE_LINKER=lld \
  -DCLVK_CLSPV_ONLINE_COMPILER=ON

log "Building with ${JOBS} jobs (compiles pinned LLVM -- this is the long part)"
cmake --build "${BUILD_DIR}" -j"${JOBS}"

# ---------------------------------------------------------------- install
LIB="$(find "${BUILD_DIR}" -maxdepth 2 -name 'libOpenCL.so*' -type f | head -n1 || true)"
[ -n "${LIB}" ] || { echo "clvk libOpenCL.so not found in ${BUILD_DIR}" >&2; exit 1; }

log "Installing to ${PREFIX}"
$SUDO install -d "${PREFIX}"
$SUDO install -m755 "${LIB}" "${PREFIX}/libclvk.so"
# Own SONAME so it can never be confused with the ICD loader's libOpenCL.so.1
$SUDO patchelf --set-soname libclvk.so "${PREFIX}/libclvk.so"

CLSPV_BIN="$(find "${BUILD_DIR}" -maxdepth 4 -name clspv -type f -perm -u+x | head -n1 || true)"
if [ -n "${CLSPV_BIN}" ]; then
  $SUDO install -m755 "${CLSPV_BIN}" "${PREFIX}/clspv"
  echo "installed offline clspv: ${PREFIX}/clspv"
fi

# Verify ELF ICD exports before purging build toolchain (nm comes from binutils)
NM_OUT="$(nm -D --defined-only "${PREFIX}/libclvk.so")"
if grep -E ' [TW] clGetExtensionFunctionAddress(@|$)' <<<"${NM_OUT}" >/dev/null \
   && grep -E ' [TW] clGetPlatformInfo(@|$)' <<<"${NM_OUT}" >/dev/null; then
  echo "ICD entry points: ok (clGetExtensionFunctionAddress + clGetPlatformInfo)"
else
  echo "ERROR: missing required cl_khr_icd exports in ${PREFIX}/libclvk.so" >&2
  exit 1
fi

log "Registering ICD"
$SUDO install -d /etc/OpenCL/vendors
echo "${PREFIX}/libclvk.so" | $SUDO tee /etc/OpenCL/vendors/clvk.icd >/dev/null

# ---------------------------------------------------------------- vulkan pin
# Two RADV jsons (own Mesa + distro Mesa) make clvk list the same GPU twice.
if [ -z "${RADV_JSON:-}" ]; then
  RADV_JSON="$(ls /usr/local/share/vulkan/icd.d/radeon_icd*.json 2>/dev/null | head -n1 || true)"
  [ -z "${RADV_JSON}" ] && RADV_JSON="$(ls /usr/share/vulkan/icd.d/radeon_icd*.json 2>/dev/null | head -n1 || true)"
fi

log "Writing /etc/profile.d/clvk.sh"
{
  echo "# clvk runtime environment"
  [ -n "${RADV_JSON}" ] && echo "export VK_DRIVER_FILES=${RADV_JSON}"
  [ -n "${CLSPV_BIN}" ] && echo "export CLVK_CLSPV_PATH=${PREFIX}/clspv"
  echo "export CLVK_LOG=\${CLVK_LOG:-1}"
} | $SUDO tee /etc/profile.d/clvk.sh >/dev/null
cat /etc/profile.d/clvk.sh

# ---------------------------------------------------------------- cleanup
log "Cleaning up build workspace, build dependencies, and apt caches"
cd /
rm -rf "${WORKDIR}"
if [ "${#NEW_BUILD_DEPS[@]}" -gt 0 ]; then
  DEBIAN_FRONTEND=noninteractive $SUDO apt-get purge -y --auto-remove "${NEW_BUILD_DEPS[@]}"
fi
$SUDO apt-get clean
$SUDO rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------- verify
log "Verification (post-cleanup runtime environment)"
# shellcheck disable=SC1091
. /etc/profile.d/clvk.sh

LDD_OUT="$(ldd "${PREFIX}/libclvk.so")"
if grep 'not found' <<<"${LDD_OUT}"; then
  echo "missing deps above" >&2
  exit 1
fi
echo "Shared library dependencies: ok"

if [ "${SKIP_GPU_VERIFY}" != "1" ] && compgen -G "/dev/dri/renderD*" >/dev/null; then
  vulkaninfo --summary 2>/dev/null | grep -E 'deviceName|driverName' || true
  clinfo -l
else
  echo "Skipping runtime GPU probe (vulkaninfo/clinfo): no /dev/dri/renderD* device present."
fi

cat <<EOF

Done. Notes:
  - docker exec shells are not login shells: run '. /etc/profile.d/clvk.sh'
    or pass VK_DRIVER_FILES via 'docker run -e'.
  - Both rusticl and clvk should now be listed; pin Qrack with
    QRACK_OCL_DEFAULT_DEVICE=<index from 'clinfo -l' order>.
EOF
