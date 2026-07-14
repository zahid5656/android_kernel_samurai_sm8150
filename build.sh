#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# samurai-local-build-out-gcp v2026-07-14-r3
#   * Keeps all outputs in ./out only
#   * No source defconfig edits
#   * Optional GCP_SETUP=1 preflight installs packages, clang, disk check
#   * Optional GCS_BUCKET env uploads artifacts at end
#   * KSU‑Next + SUSFS auto‑fragment into out/.config only
#   * Refuses tracked dirty source changes; ignores ./out and build.sh
#   * Works on local PC or fresh GCP Ubuntu VM
# ----------------------------------------------------------------------------
# Usage (local PC):
#     chmod +x build.sh && ./build.sh
#
# Usage (GCP VM):
#     GCP_SETUP=1 GCS_BUCKET=my-kernel-builds ./build.sh
# ============================================================================

################################################################################
# 0. Globals & helpers
################################################################################
REPO_DIR=${REPO_DIR:-$(pwd)}
OUT_DIR=${OUT_DIR:-$REPO_DIR/out}
BUILD_USER=${BUILD_USER:-samurai}
BUILD_HOST=${BUILD_HOST:-titan}
ARCH=arm64
DEFCONFIG_MAIN=samurai_defconfig
DEFCONFIG_EXTRA=vendor/debugfs.config
BUILD_TARGETS="Image.gz-dtb dtbo.img"
BUILD_LOG=$OUT_DIR/build.log
AUTOCONFIG=$OUT_DIR/samurai-auto.config
SCRIPT_VERSION="2026-07-14-r3-gcp"

log() { echo -e "[\e[1;32mINFO\e[0m] $*"; }
fail() { echo -e "[\e[1;31mFAIL\e[0m] $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "missing command: $1"; }

################################################################################
# 1. GCP preflight (optional)
################################################################################
if [[ "${GCP_SETUP:-0}" == "1" ]]; then
  log "GCP preflight enabled"
  # Disk space check
  free_gb=$(df -BG "$HOME" | awk 'NR==2 {gsub("G",""); print $4}')
  (( free_gb < 35 )) && fail "${free_gb}GB free; need 35GB+"

  # Minimal packages
  pkgs=(git make zip ccache flex bison bc cpio libssl-dev libelf-dev python3 \
        binutils-aarch64-linux-gnu binutils-arm-linux-gnueabi)
  missing=()
  for p in "${pkgs[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if (( ${#missing[@]} )); then
    sudo apt-get update -qq
    sudo apt-get install -y "${missing[@]}"
  fi

  # Toolchain fallback
  if ! command -v clang >/dev/null 2>&1; then
    sudo apt-get install -y clang lld llvm
  fi
fi

################################################################################
# 2. Clean‑source enforcement
################################################################################
cd "$REPO_DIR" || fail "run from repo root"
log "Script $SCRIPT_VERSION"
log "Repo $(git rev-parse --show-toplevel) @ $(git rev-parse --short HEAD)"

# allow out/ and build.sh only
if ! git diff --quiet -- . ':!out' ':!build.sh'; then
  fail "tracked changes detected; commit/restore first"
fi
if ! git diff --cached --quiet -- . ':!out' ':!build.sh'; then
  fail "staged changes detected; unstage first"
fi
untracked=$(git ls-files --others --exclude-standard | grep -vE '^(out/|build\.sh)$' || true)
[[ -n $untracked ]] && fail "untracked files exist:\n$untracked"

################################################################################
# 3. Prepare OUT
################################################################################
rm -rf "$OUT_DIR" && mkdir -p "$OUT_DIR"

# python2 shim for dtbo.img
mkdir -p "$OUT_DIR/bin"
if ! command -v python2 >/dev/null 2>&1; then
  need python3
  ln -sf "$(command -v python3)" "$OUT_DIR/bin/python2"
  export PATH="$OUT_DIR/bin:$PATH"
fi

################################################################################
# 4. Toolchain & CC
################################################################################
if [[ -f ./toolchain.sh ]]; then source ./toolchain.sh; fi
if command -v ccache >/dev/null 2>&1; then
  export CC="clang"            # real compiler
  export CCACHE="ccache"       # kernel make picks this up automatically
else
  export CC="clang"
fi

need git; need make; need clang; need python2

################################################################################
# 5. Generate config with auto‑fragment
################################################################################
log "Defconfig + auto fragment"
make O="$OUT_DIR" ARCH=$ARCH CC="$CC" LLVM=1 LLVM_IAS=1 \
     CLANG_TRIPLE=aarch64-linux-gnu- CROSS_COMPILE=aarch64-linux-gnu- \
     CROSS_COMPILE_ARM32=arm-linux-gnueabi- $DEFCONFIG_MAIN $DEFCONFIG_EXTRA

cfg="$OUT_DIR/.config"; [[ -f $cfg ]] || fail "defconfig failed"
:> "$AUTOCONFIG"
add_cfg() { echo "$1" >> "$AUTOCONFIG"; }
add_cfg "CONFIG_KSU=y"; add_cfg "CONFIG_KSU_MANUAL_HOOK=y"
# SUSFS symbols if present
symbols=(CONFIG_KSU_SUSFS CONFIG_KSU_SUSFS_SUS_SU CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT)
for s in "${symbols[@]}"; do
  grep -Rqs "config ${s#CONFIG_}" . && add_cfg "${s}=y"
done

# apply fragment
cat "$AUTOCONFIG" >> "$cfg"
make O="$OUT_DIR" ARCH=$ARCH olddefconfig >/dev/null
cp "$cfg" "$OUT_DIR/kernel.config"

################################################################################
# 6. Build
################################################################################
log "Building ..."
make -j"$(nproc --all)" O="$OUT_DIR" ARCH=$ARCH CC="$CC" LLVM=1 LLVM_IAS=1 \
     CLANG_TRIPLE=aarch64-linux-gnu- CROSS_COMPILE=aarch64-linux-gnu- \
     CROSS_COMPILE_ARM32=arm-linux-gnueabi- $BUILD_TARGETS 2>&1 | tee "$BUILD_LOG"

for f in Image.gz-dtb dtbo.img; do
  src="$OUT_DIR/arch/arm64/boot/$f"; [[ -s $src ]] || fail "$f missing";
  cp "$src" "$OUT_DIR/$f";
  sha256sum "$OUT_DIR/$f" >> "$OUT_DIR/SHA256SUMS";
done

################################################################################
# 7. Optional GCS upload
################################################################################
if [[ -n "${GCS_BUCKET:-}" ]]; then
  need gsutil
  ts=$(date +%Y%m%d_%H%M%S)
  gsutil -m cp -r "$OUT_DIR/" "gs://$GCS_BUCKET/$(git rev-parse --abbrev-ref HEAD)/$ts/"
  log "Artifacts uploaded to gs://$GCS_BUCKET/..."
fi

log "DONE. Artifacts in $OUT_DIR"
