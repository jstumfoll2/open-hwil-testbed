#!/usr/bin/env bash
# Build a mainline Linux kernel with PREEMPT_RT as RPM (Rocky/RHEL/Fedora) or
# .deb (Debian/Ubuntu) packages.
#
# PREEMPT_RT is in mainline since 6.12, so no patch set is needed. The script
# downloads a kernel.org release, checks its SHA-256, starts from the running
# kernel's config, turns on full real-time preemption plus a few bench-friendly
# options, and runs `make binrpm-pkg` (or `bindeb-pkg`).
#
# Usage:
#   tools/rt/build_rt_kernel.sh [options]
#
# Options:
#   --version X.Y.Z    kernel version (default: newest longterm on kernel.org)
#   --workdir DIR      where to download and build (default: ~/rt-kernel)
#   --jobs N           parallel jobs (default: nproc)
#   --localmodconfig   only build modules that are loaded right now. Much faster
#                      (often 4-6x), but plug in every USB device you will use
#                      (Pixhawk, serial adapters, CAN, storage) before running.
#   --config FILE      base config (default: /boot/config-$(uname -r), else defconfig)
#   --suffix STR       LOCALVERSION suffix (default: -hwil-rt)
#   --pkg rpm|deb      package type (default: rpm if dnf is present, else deb)
#   --configure-only   stop after writing .config (useful for checking)
#   --install-deps     install the build dependencies first (dnf or apt-get)
#   -h, --help         show this help
set -euo pipefail

VERSION=""
WORKDIR="${HOME}/rt-kernel"
JOBS="$(nproc)"
LOCALMOD=0
BASECONFIG=""
SUFFIX="-hwil-rt"
CONFIGURE_ONLY=0
INSTALL_DEPS=0
PKG=""

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --workdir) WORKDIR="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --localmodconfig) LOCALMOD=1; shift ;;
    --config) BASECONFIG="$2"; shift 2 ;;
    --suffix) SUFFIX="$2"; shift 2 ;;
    --pkg) PKG="$2"; shift 2 ;;
    --configure-only) CONFIGURE_ONLY=1; shift ;;
    --install-deps) INSTALL_DEPS=1; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[[ "$(uname -m)" == "x86_64" ]] || echo "warning: tested on x86_64 only; ARCH=$(uname -m)" >&2

if [[ -z "$PKG" ]]; then
  if command -v dnf >/dev/null; then PKG=rpm; else PKG=deb; fi
fi
case "$PKG" in
  rpm)
    DEPS=(gcc make bc bison flex openssl openssl-devel elfutils-libelf-devel ncurses-devel
          dwarves perl rpm-build rsync cpio kmod zstd xz tar curl python3 dracut)
    INSTALLER=(sudo dnf install -y)
    PKGTOOL=rpmbuild ;;
  deb)
    DEPS=(build-essential bc bison flex libssl-dev libelf-dev libncurses-dev dwarves
          dpkg-dev debhelper rsync cpio kmod zstd xz-utils curl ca-certificates python3)
    INSTALLER=(sudo apt-get install -y)
    PKGTOOL=dpkg-buildpackage ;;
  *) die "--pkg must be rpm or deb" ;;
esac
if [[ $INSTALL_DEPS -eq 1 ]]; then
  log "installing build dependencies"
  if [[ $PKG == deb ]]; then sudo apt-get update; fi
  "${INSTALLER[@]}" "${DEPS[@]}"
fi
for tool in make gcc bison flex bc curl xz rsync cpio python3 perl "$PKGTOOL"; do
  command -v "$tool" >/dev/null || die "missing '$tool'. Re-run with --install-deps, or: ${INSTALLER[*]} ${DEPS[*]}"
done

if [[ -z "$VERSION" ]]; then
  log "looking up newest longterm kernel on kernel.org"
  VERSION="$(curl -fsSL https://www.kernel.org/releases.json | python3 -c '
import json, sys
rel = json.load(sys.stdin)["releases"]
lts = [r["version"] for r in rel if r["moniker"] == "longterm" and not r["iseol"]]
print(lts[0] if lts else "")')"
  [[ -n "$VERSION" ]] || die "could not read releases.json; pass --version"
fi
MAJOR="${VERSION%%.*}"
MINOR="$(echo "$VERSION" | cut -d. -f2)"
if (( MAJOR < 6 || (MAJOR == 6 && MINOR < 12) )); then
  die "$VERSION predates mainline PREEMPT_RT (6.12); pick 6.12 or newer"
fi
log "kernel $VERSION, workdir $WORKDIR, $JOBS jobs"

mkdir -p "$WORKDIR"
cd "$WORKDIR"
TARBALL="linux-${VERSION}.tar.xz"
BASEURL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR}.x"
if [[ ! -f "$TARBALL" ]]; then
  log "downloading $TARBALL"
  curl -fL --retry 3 -o "$TARBALL.part" "$BASEURL/$TARBALL"
  mv "$TARBALL.part" "$TARBALL"
fi
log "checking SHA-256 against kernel.org sha256sums.asc"
curl -fsSL -o sha256sums.asc "$BASEURL/sha256sums.asc"
grep " ${TARBALL}\$" sha256sums.asc | sha256sum -c - || die "checksum mismatch for $TARBALL"
if command -v gpg >/dev/null && gpg --list-keys torvalds@kernel.org gregkh@kernel.org >/dev/null 2>&1; then
  gpg --verify sha256sums.asc || die "bad signature on sha256sums.asc"
else
  echo "    (signature not checked: import the kernel.org signing keys to also verify sha256sums.asc, see https://www.kernel.org/signature.html)"
fi

SRC="linux-${VERSION}"
if [[ ! -d "$SRC" ]]; then
  log "unpacking"
  tar -xf "$TARBALL"
fi
cd "$SRC"

if [[ -z "$BASECONFIG" && -f "/boot/config-$(uname -r)" ]]; then
  BASECONFIG="/boot/config-$(uname -r)"
fi
if [[ -n "$BASECONFIG" ]]; then
  log "base config: $BASECONFIG"
  cp "$BASECONFIG" .config
  make olddefconfig >/dev/null
else
  log "no distro config found, starting from defconfig"
  make defconfig >/dev/null
fi
if [[ $LOCALMOD -eq 1 ]]; then
  log "trimming to currently loaded modules (localmodconfig)"
  yes '' | make localmodconfig >/dev/null
fi

C=scripts/config
# Real-time preemption (PREEMPT_RT still sits behind EXPERT).
$C -e EXPERT -d PREEMPT_NONE -d PREEMPT_VOLUNTARY -d PREEMPT -d PREEMPT_LAZY -e PREEMPT_RT
# 1 kHz tick and tickless isolated cores (for nohz_full= / isolcpus=).
$C -d HZ_250 -d HZ_300 -d HZ_100 -e HZ_1000 --set-val HZ 1000
$C -d NO_HZ_IDLE -e NO_HZ_FULL -e RCU_NOCB_CPU
# Start in the performance governor; no frequency ramps mid-frame.
$C -e CPU_FREQ_DEFAULT_GOV_PERFORMANCE -d CPU_FREQ_DEFAULT_GOV_SCHEDUTIL -d CPU_FREQ_DEFAULT_GOV_ONDEMAND
# Distro configs point at signing certs that are not in the kernel tree.
$C --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS "" \
   --set-str SYSTEM_BLACKLIST_HASH_LIST ""
$C -d MODULE_SIG_ALL --set-str MODULE_SIG_KEY "certs/signing_key.pem"
# No debug info: the build is several times faster and the packages far smaller.
$C -d DEBUG_INFO -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -d DEBUG_INFO_DWARF4 -d DEBUG_INFO_DWARF5 \
   -d DEBUG_INFO_BTF -e DEBUG_INFO_NONE
# Latency tracers are cheap when off and handy when chasing a spike.
$C -e FTRACE -e FUNCTION_TRACER -e OSNOISE_TRACER -e TIMERLAT_TRACER
$C --set-str LOCALVERSION "$SUFFIX" -d LOCALVERSION_AUTO
make olddefconfig >/dev/null

check() { grep -q "^$1\$" .config || die "$1 did not stick in .config (a dependency is missing)"; }
check CONFIG_PREEMPT_RT=y
check CONFIG_HZ_1000=y
check CONFIG_NO_HZ_FULL=y
log ".config ready: $(grep -E '^CONFIG_(PREEMPT_RT|HZ|NO_HZ_FULL)=' .config | tr '\n' ' ')"

if [[ $CONFIGURE_ONLY -eq 1 ]]; then
  log "configure-only: stopping. Config is at $PWD/.config"
  exit 0
fi

log "building $PKG packages (this takes a while: ~20-40 min trimmed, 1-3 h full config on a mini PC)"
START=$(date +%s)
if [[ $PKG == deb ]]; then
  make -j"$JOBS" bindeb-pkg LOCALVERSION= KDEB_PKGVERSION="${VERSION}-1"
else
  make -j"$JOBS" binrpm-pkg LOCALVERSION=
fi
END=$(date +%s)
log "built in $(( (END - START) / 60 )) min"
KREL="$(make -s kernelrelease LOCALVERSION=)"

if [[ $PKG == rpm ]]; then
  mkdir -p "$WORKDIR/rpms"
  find "$PWD/rpmbuild/RPMS" -name '*.rpm' -newer .config -exec cp {} "$WORKDIR/rpms/" \;
  IMG=""
  for f in "$WORKDIR"/rpms/kernel-[0-9]*.rpm; do [[ -f "$f" ]] && IMG="$f"; done
  [[ -n "$IMG" ]] || die "no kernel RPM found under $PWD/rpmbuild/RPMS"
  cat <<EOF

Done: kernel $KREL. RPMs copied to $WORKDIR/rpms/:
$(ls -1 "$WORKDIR"/rpms/)

Install ONLY the kernel package. Skip kernel-headers: it would replace the
distro package that glibc builds against.
  sudo dnf install $IMG
  sudo grubby --set-default /boot/vmlinuz-$KREL
  sudo reboot
EOF
else
  cd "$WORKDIR"
  IMG=""; HDR=""
  for f in linux-image-"${KREL}"_*.deb; do [[ -f "$f" ]] && IMG="$f"; done
  for f in linux-headers-"${KREL}"_*.deb; do [[ -f "$f" ]] && HDR="$f"; done
  [[ -n "$IMG" ]] || die "no linux-image package found in $WORKDIR"
  cat <<EOF

Done: kernel $KREL. Packages in $WORKDIR:
  $IMG
  ${HDR:-"(no headers package)"}

Install and reboot:
  sudo dpkg -i $WORKDIR/$IMG ${HDR:+$WORKDIR/$HDR}
  sudo reboot
EOF
fi
cat <<EOF

If Secure Boot is on, this unsigned kernel will not boot. Turn Secure Boot off
in the BIOS, or sign it with your own MOK key (see docs/rt-kernel.md). The old
kernel stays installed; pick it in the boot menu if anything goes wrong.

After reboot:  tools/rt/check_rt.sh
EOF
