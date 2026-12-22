#!/bin/bash
set -euo pipefail
umask 0022

VERIFY_ONLY=0
FORCE_BUILD=0
CLEAN_BUILD=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --verify-only) VERIFY_ONLY=1; shift ;;
    --force) FORCE_BUILD=1; shift ;;
    --clean) CLEAN_BUILD=1; FORCE_BUILD=1; shift ;;
    *) break ;;
  esac
done

if [[ "$VERIFY_ONLY" -eq 1 ]]; then
  VERIFY_ROOT=$(mktemp -d)
  trap 'rm -rf "$VERIFY_ROOT"' EXIT
  REPO_DIR="$VERIFY_ROOT/repo"
  WORK_DIR="$VERIFY_ROOT/work"
  STATE_FILE="$VERIFY_ROOT/state"
else
  REPO_DIR="/var/local/kernel-repo"
  WORK_DIR="/var/cache/custom-kernel-build"
  STATE_FILE="/var/lib/local-kernel-repo-state"
fi
PATCH_REPO="$WORK_DIR/kernel-patches"
KEYRING="/etc/kernel-signing-keys.gpg"
LOCAL_SUFFIX="-cachy-znver5"
META_PKG="linux-custom-cachy-znver5"

PROTO="https://"
CACHY_REPO="https://"$(printf "%s/%s/%s" "github.com" "firelzrd" "bore-scheduler.git")
RELEASES_JSON="${PROTO}www.kernel.org/releases.json"
TORVALDS_GIT="${PROTO}git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
CDN_BASE="${PROTO}cdn.kernel.org/pub/linux/kernel"

NVIDIA_DKMS_VER=$(dkms status 2>/dev/null | awk -F"[,:/ ]+" '/^nvidia/ {print $1"/"$2; exit}' || true)

echo "Starting custom kernel build check..."
if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1; then
  apt-get update && apt-get install -y clang lld llvm
fi
if [[ "$CLEAN_BUILD" -eq 1 && "$VERIFY_ONLY" -eq 0 ]]; then
  echo "Clean build requested: purging cached kernel sources, ccache, and build state..."
  find "${WORK_DIR:?}" -mindepth 1 -delete 2>/dev/null || true
  find /var/cache/ccache-kernel -mindepth 1 -delete 2>/dev/null || true
  rm -f "$STATE_FILE"
  apt-get clean
fi
mkdir -p "$WORK_DIR" "$REPO_DIR"
chmod 700 "$WORK_DIR"
cd "$WORK_DIR"

# Sync CachyOS kernel-patches over TLS with strict object integrity checks
echo "Syncing BORE scheduler patches from ${CACHY_REPO}..."
if [[ ! -d "$PATCH_REPO" ]]; then
  git clone --depth 1 -c transfer.fsckObjects=true "$CACHY_REPO" "$PATCH_REPO"
else
  git -C "$PATCH_REPO" fetch --depth 1 origin
  git -C "$PATCH_REPO" reset --hard FETCH_HEAD
fi
echo "Verifying BORE patch repository object and working tree integrity..."
git -C "$PATCH_REPO" fsck --full --strict
[[ -z "$(git -C "$PATCH_REPO" status --porcelain)" ]] || { echo "ERROR: BORE patch repository working tree verification failed!"; exit 1; }

TRACK="${1:-testing}"
if [[ "$TRACK" == "testing" && -d "$PATCH_REPO/patches/testing" ]]; then
  SEARCH_DIR="$PATCH_REPO/patches/testing"
elif [[ "$TRACK" == "testing" || "$TRACK" == "stable" ]]; then
  SEARCH_DIR="$PATCH_REPO/patches/stable"
else
  SEARCH_DIR="$PATCH_REPO/patches/$TRACK"
fi

AVAILABLE_SERIES=$(find "$SEARCH_DIR" -maxdepth 3 -type f -name '0001-linux*-bore-*.patch' -printf '%f\n' | sed -E 's/^0001-linux([0-9]+\.[0-9]+).*/\1/' | sort -Vu | paste -sd, -)
if [[ -z "$AVAILABLE_SERIES" ]]; then
  echo "No matching BORE patch series found for track: $TRACK"
  exit 0
fi

PATCH_COMMIT=$(git -C "$PATCH_REPO" rev-parse --short HEAD)

# Query kernel.org releases.json over HTTPS for the highest matching series on the requested track
read -r TARGET_SERIES LATEST_VER < <(curl -fsSL --proto '=https' --tlsv1.2 "$RELEASES_JSON" | python3 -c "
import sys, json
track = '$TRACK'
series_list = [s for s in '$AVAILABLE_SERIES'.split(',') if s]
releases = json.load(sys.stdin)['releases']
for s in reversed(series_list):
    for r in releases:
        v = r['version']
        if v == s or v.startswith(s + '.') or (track != 'stable' and v.startswith(s + '-rc')):
            print(s, v)
            sys.exit(0)
print(' ')
")

if [[ -z "$LATEST_VER" ]]; then
  echo "No matching kernel.org release found yet for CachyOS series $TARGET_SERIES."
  exit 0
fi

BUILD_ID="${LATEST_VER}+cachy-${PATCH_COMMIT}"
if [[ "$FORCE_BUILD" -eq 0 && -f "$STATE_FILE" ]] && grep -qx "$BUILD_ID" "$STATE_FILE"; then
  echo "Repository already contains validated build $BUILD_ID."
  exit 0
fi

echo "Preparing and verifying cryptographic signatures for $BUILD_ID..."
rm -rf "${WORK_DIR:?}/"*.deb "${WORK_DIR:?}/meta-build" "${WORK_DIR:?}/dkms-test"

# Download (or reuse cached) and cryptographically verify kernel source against kernel.org PGP keys
if [[ "$LATEST_VER" == *"-rc"* ]]; then
  if [[ -d "linux-${LATEST_VER}/.git" ]]; then
    echo "Reusing cached mainline tag v${LATEST_VER} source..."
    cd "linux-${LATEST_VER}"
    git reset --hard -q "tags/v${LATEST_VER}"
    git clean -fdx -q
  else
    rm -rf "${WORK_DIR:?}/linux-"* "${WORK_DIR:?}/"*.tar*
    mkdir -p "linux-${LATEST_VER}" && cd "linux-${LATEST_VER}"
    git init -q
    git config transfer.fsckObjects true
    echo "Pulling mainline tag v${LATEST_VER} from ${TORVALDS_GIT}..."
    git fetch --depth 1 "$TORVALDS_GIT" "refs/tags/v${LATEST_VER}:refs/tags/v${LATEST_VER}"
    git checkout -q "tags/v${LATEST_VER}"
  fi

  GPGV_WRAP=$(mktemp)
  printf '#!/bin/bash\nexec gpgv --keyring %q --status-fd=1 "${@: -2}"\n' "$KEYRING" > "$GPGV_WRAP"
  chmod 700 "$GPGV_WRAP"
  git -c "gpg.program=$GPGV_WRAP" verify-tag "v${LATEST_VER}" \
    || { rm -f "$GPGV_WRAP"; echo "ERROR: PGP signature verification failed for tag v${LATEST_VER}!"; exit 1; }
  rm -f "$GPGV_WRAP"
  [[ -z "$(git status --porcelain)" ]] || { echo "ERROR: Post-checkout working tree verification failed for v${LATEST_VER}!"; exit 1; }
else
  MAJOR=$(echo "$LATEST_VER" | cut -d. -f1)
  BASE_URL="${CDN_BASE}/v${MAJOR}.x"
  TARBALL="linux-${LATEST_VER}.tar.xz"
  SIGNFILE="linux-${LATEST_VER}.tar.sign"

  echo "Downloading ${TARBALL} and ${SIGNFILE} from ${BASE_URL}..."
  curl -fSL --proto '=https' --tlsv1.2 "${BASE_URL}/${TARBALL}" -o "$TARBALL"
  curl -fSL --proto '=https' --tlsv1.2 "${BASE_URL}/${SIGNFILE}" -o "$SIGNFILE"

  xz -cd "$TARBALL" | gpgv --keyring "$KEYRING" "$SIGNFILE" - \
    || { echo "ERROR: PGP signature verification failed for ${TARBALL}!"; exit 1; }

  tar -xf "$TARBALL"
  tar -df "$TARBALL" || { echo "ERROR: Post-extraction parity check failed for ${TARBALL}!"; exit 1; }
  cd "linux-${LATEST_VER}"
fi

echo "Cryptographic signature verified successfully."

# Apply upstream BORE scheduler patch for TARGET_SERIES
BORE_PATCH=$(find "$SEARCH_DIR" -maxdepth 3 -type f -name "0001-linux${TARGET_SERIES}*-bore-*.patch" | sort -V | tail -n 1)
echo "=== BORE Patch Audit ==="
echo "Patch file: $BORE_PATCH"
sha256sum "$BORE_PATCH"
echo "Modified files:"
grep -E "^(\+\+\+|---) " "$BORE_PATCH"
while true; do
    read -r -p "Apply this BORE patch? [y=apply / v=view full diff / N=abort]: " PATCH_ANS < /dev/tty || PATCH_ANS="N"
    case "$PATCH_ANS" in
        [vV]) less "$BORE_PATCH" < /dev/tty > /dev/tty ;;
        [yY]) break ;;
        *) echo "Aborted: BORE patch rejected by user."; exit 1 ;;
    esac
done
echo "Applying BORE patch: $BORE_PATCH"
patch --fuzz=0 -p1 < "$BORE_PATCH"

if [[ "$VERIFY_ONLY" -eq 1 ]]; then
  exit 0
fi

# Start from stock Ubuntu config and trim unused drivers with localmodconfig
STOCK_CFG=$(for c in /boot/config-*; do [[ -f "$c" && "$c" != *cachy* ]] && printf "%s\n" "$c" || true; done | sort -V | tail -n 1)
cp "$STOCK_CFG" .config
(yes "" || true) | make localmodconfig

# Enforce Ubuntu core, LUKS2/LVM, KVM, USB Audio/MIDI, Valve Index FBT, NTSync, & znver5
scripts/config --set-str SYSTEM_TRUSTED_KEYS ""
scripts/config --set-str SYSTEM_REVOCATION_KEYS ""
scripts/config --enable DEBUG_INFO_BTF
scripts/config --disable DEBUG_INFO_BTF_MODULES

# Zen 5 (-march=native), BORE scheduler, NTSync, & 1000Hz Preemption
scripts/config --enable X86_NATIVE_CPU

scripts/config --enable RUST
scripts/config --enable RUST_FW_LOADER_ABSTRACTIONS
scripts/config --enable RUST_PHYLIB_ABSTRACTIONS
scripts/config --enable RUST_OVERFLOW_CHECKS
scripts/config --enable SCHED_BORE
scripts/config --enable SCHED_CLASS_EXT
scripts/config --enable NTSYNC
scripts/config --enable PREEMPT
scripts/config --disable PREEMPT_VOLUNTARY
scripts/config --enable HZ_1000
scripts/config --set-val HZ 1000

# LUKS2, LVM, & NVMe Storage Safeguards
scripts/config --enable BLK_DEV_DM
scripts/config --enable DM_CRYPT
scripts/config --enable DM_MIRROR
scripts/config --enable DM_SNAPSHOT
scripts/config --enable CRYPTO_AES_NI_INTEL
scripts/config --enable CRYPTO_XTS
scripts/config --enable BLK_DEV_NVME
scripts/config --enable EXT4_FS

# KVM & Virtualization (AMD-V, VFIO, VirtIO, Bridge/NAT)
scripts/config --module KVM
scripts/config --module KVM_AMD
scripts/config --module VHOST_NET
scripts/config --module VHOST_VSOCK
scripts/config --module TUN
scripts/config --module BRIDGE
scripts/config --module VFIO
scripts/config --module VFIO_PCI
scripts/config --module VIRTIO_NET
scripts/config --module VIRTIO_BLK
scripts/config --module VIRTIO_SCSI

# USB Audio Interfaces & MIDI
scripts/config --enable SOUND
scripts/config --module SND
scripts/config --module SND_USB_AUDIO
scripts/config --module SND_RAWMIDI
scripts/config --module SND_SEQ
scripts/config --module SND_SEQ_DUMMY
scripts/config --module SND_SEQ_MIDI
scripts/config --module SND_HRTIMER

# Valve Index, Watchman Dongles, & Full Body Tracking
scripts/config --enable HID
scripts/config --enable HIDRAW
scripts/config --module HID_GENERIC
scripts/config --module USB_HID
scripts/config --module USB_ACM
scripts/config --module BT
scripts/config --module BT_HCIBTUSB
scripts/config --module UINPUT

# Use Clang + LLD ThinLTO if available, else fall back to GCC -O3
if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
  scripts/config --disable LTO_NONE
  scripts/config --enable LTO_CLANG_THIN
  MAKE_TOOLCHAIN=(LLVM=1 CC="ccache clang" HOSTCC="ccache clang")
else
  echo "ld.lld not available (offline); falling back to GCC -O3."
  scripts/config --enable LTO_NONE
  scripts/config --disable LTO_CLANG_THIN
  MAKE_TOOLCHAIN=(CC="ccache gcc")
fi

make "${MAKE_TOOLCHAIN[@]}" olddefconfig

# Compile .deb packages with ccache (16 threads on Ryzen 7 9700X)
export CCACHE_DIR="/var/cache/ccache-kernel"
export CCACHE_BASEDIR="/var/cache/custom-kernel-build"
export CCACHE_NOHASHDIR=1
export CCACHE_SLOPPINESS="file_macro,time_macros"
ccache -M 10G >/dev/null
PKG_VER="${LATEST_VER//-/\~}+cachy.z$(date -u +%Y%m%d.%H%M%S).${PATCH_COMMIT}"
make -j12 "${MAKE_TOOLCHAIN[@]}" KCFLAGS="-march=native -O3" bindeb-pkg \
  LOCALVERSION="$LOCAL_SUFFIX" \
  KDEB_PKGVERSION="$PKG_VER"

# Gatekeeping check: Verify NVIDIA DKMS compiles cleanly before publishing to apt
cd "$WORK_DIR"
HEADERS_DEB=$(ls linux-headers-*"${LOCAL_SUFFIX}"_*.deb)
IMAGE_DEB=$(ls linux-image-*"${LOCAL_SUFFIX}"_*.deb)
IMG_PKG_NAME=$(dpkg-deb -f "$IMAGE_DEB" Package)
HDR_PKG_NAME=$(dpkg-deb -f "$HEADERS_DEB" Package)
FULL_KVER="${IMG_PKG_NAME#linux-image-}"

TEST_ROOT="$WORK_DIR/dkms-test"
rm -rf "$TEST_ROOT" && mkdir -p "$TEST_ROOT"
dpkg-deb -x "$HEADERS_DEB" "$TEST_ROOT"

if [[ -n "$NVIDIA_DKMS_VER" ]]; then
  echo "Testing DKMS build for $NVIDIA_DKMS_VER against $FULL_KVER..."
  if ! dkms build "$NVIDIA_DKMS_VER" -k "$FULL_KVER" --kernelsourcedir "$TEST_ROOT/usr/src/linux-headers-$FULL_KVER"; then
    echo "ERROR: NVIDIA DKMS build failed for $FULL_KVER. Aborting publish to apt repo."
    rm -rf "$TEST_ROOT"
    exit 1
  fi
  dkms remove "$NVIDIA_DKMS_VER" -k "$FULL_KVER" --no-depmod || true
fi
rm -rf "$TEST_ROOT"

# Build tracking metapackage so 'apt upgrade' transitions across kernel versions automatically
mkdir -p "$WORK_DIR/meta-build" && cd "$WORK_DIR/meta-build"
cat > "$META_PKG" << INNER_EOF
Section: metapackages
Priority: optional
Standards-Version: 4.6.2

Package: $META_PKG
Version: $PKG_VER
Maintainer: Local Kernel Builder <root@localhost>
Depends: $IMG_PKG_NAME (= $PKG_VER), $HDR_PKG_NAME (= $PKG_VER)
Architecture: amd64
Description: Custom CachyOS znver5 Linux kernel metapackage
 Tracks the latest locally validated CachyOS-patched kernel build.
INNER_EOF
TMPDIR="$WORK_DIR/meta-build" equivs-build "$META_PKG"

# Publish validated .deb packages and sign apt repository metadata
rm -f "$REPO_DIR/${IMG_PKG_NAME}"_*.deb "$REPO_DIR/${HDR_PKG_NAME}"_*.deb "$REPO_DIR/${META_PKG}"_*.deb
cp "$WORK_DIR/$IMAGE_DEB" "$WORK_DIR/$HEADERS_DEB" "$WORK_DIR/meta-build/${META_PKG}"_*.deb "$REPO_DIR/"
cd "$REPO_DIR"
# Retain only current + 1 past custom kernel version in /var/local/kernel-repo
mapfile -t OLD_DEBS < <(ls -1t /var/local/kernel-repo/linux-image-*-cachy-znver5_*.deb 2>/dev/null | tail -n +3)
for img in "${OLD_DEBS[@]}"; do
  ver=$(basename "$img" | sed -E "s/^linux-image-([^_]+)_.*/\1/")
  rm -f /var/local/kernel-repo/linux-*-"${ver}"_*.deb
done
ls -1t /var/local/kernel-repo/${META_PKG}_*.deb 2>/dev/null | tail -n +3 | xargs -r rm -f
rm -rf /var/cache/custom-kernel-build/linux-* /var/cache/custom-kernel-build/*.deb /var/cache/custom-kernel-build/*.buildinfo /var/cache/custom-kernel-build/*.changes
dpkg-scanpackages . /dev/null > Packages
gzip -9kf Packages
apt-ftparchive release . > Release
gpg --homedir /root/apt-repo-key --batch --yes --clearsign -o InRelease Release

echo "${LATEST_VER}+bore-$(sha256sum "$BORE_PATCH" | cut -c1-8)" > "$STATE_FILE"
echo "Published and signed $BUILD_ID in /var/local/kernel-repo. Ready for 'apt upgrade'."
