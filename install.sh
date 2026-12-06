#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# install.sh - build & install the motu424 ALSA driver + tools on any distro.
#
# Detects the package manager (pacman/apt/dnf/yum/zypper/apk/xbps), installs the
# build dependencies (kernel headers, gcc/make, alsa-lib dev, dkms, bindgen +
# libclang, and Cargo when it is missing), then installs the kernel module via
# DKMS (so it survives kernel upgrades) and the userspace tools. Module and
# tools are Rust: the module needs a kernel built with Rust support and the
# rustc that built it. Falls back to a plain in-tree build+insmod when DKMS is
# unavailable.
#
#   ./install.sh                 # deps + DKMS install + tools + load
#   ./install.sh -y              # assume "yes" for package installs
#   ./install.sh --no-deps       # skip dependency installation
#   ./install.sh --no-dkms       # plain `make install` instead of DKMS
#   ./install.sh --no-load       # do not modprobe/insmod at the end
#   ./install.sh --tools-only    # just build the userspace tools
#   ./install.sh --gui           # also build + install the GUI (cuemix-studio)
#   ./install.sh --uninstall     # remove the module + tools
#   ./install.sh -h              # help
#
# Run from the repository root. Package installs use sudo when not already root.
set -eu

# --------------------------------------------------------------------- options
ASSUME_YES=0; DO_DEPS=1; USE_DKMS=1; DO_LOAD=1; TOOLS_ONLY=0; UNINSTALL=0
NONINTERACTIVE=0; WANT_GUI=0
for arg in "$@"; do
	case "$arg" in
	-y|--yes)        ASSUME_YES=1 ;;
	--no-deps)       DO_DEPS=0 ;;
	--no-dkms)       USE_DKMS=0 ;;
	--no-load)       DO_LOAD=0 ;;
	--tools-only)    TOOLS_ONLY=1 ;;
	--gui)           WANT_GUI=1 ;;
	--uninstall)     UNINSTALL=1 ;;
	-h|--help)       sed -n '4,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown option: $arg (try -h)" >&2; exit 2 ;;
	esac
done

# When stdin is not a terminal (piped: `curl ... | sh`), there is no way to
# answer a package-manager prompt, so default to non-interactive installs.
# A real terminal keeps the prompts. (sudo reads /dev/tty for its password
# regardless, so it still works under a pipe.)
if [ ! -t 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
	ASSUME_YES=1
	NONINTERACTIVE=1
fi

# ------------------------------------------------------------------- helpers
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$SELF_DIR"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m warning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m error:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else
	if have sudo; then SUDO="sudo"; else
		SUDO=""; warn "not root and no sudo; privileged steps may fail"
	fi
fi

[ -f dkms.conf ] || die "run from the repo root (dkms.conf not found)"
PKG=$(sed -n 's/^PACKAGE_NAME="\(.*\)"/\1/p' dkms.conf)
VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' dkms.conf)
: "${PKG:=motu424}" "${VER:=0.1.0}"
KREL=$(uname -r)
KBUILD="/lib/modules/$KREL/build"

# Building any kernel module needs the running kernel's build tree. If the deps
# step was declined or the headers package name was wrong, fail with a clear
# message instead of a cryptic "No such file or directory" from kbuild.
require_headers() {
	[ -d "$KBUILD" ] && return 0
	die "kernel build tree not found: $KBUILD
Install the headers for your running kernel ($KREL) and re-run. Expected package:
  $(kernel_headers_pkg "$PM")
If you just declined the dependency prompt, re-run and accept it (or pass -y)."
}

# The module is Rust: it builds only against a kernel with CONFIG_RUST, only
# with the exact rustc that built that kernel (Rust has no stable ABI), and
# with bindgen, which generates the ALSA bindings from the kernel headers.
# Say what is missing instead of failing deep inside kbuild.
require_rust_kernel() {
	grep -q '^CONFIG_RUST=y' "$KBUILD/.config" 2>/dev/null || \
		die "the running kernel ($KREL) has no Rust support (CONFIG_RUST), which the motu424 module needs.
Boot a kernel built with Rust support (zcat /proc/config.gz | grep CONFIG_RUST= tells you)."
	want=$(sed -n 's/^CONFIG_RUSTC_VERSION_TEXT="\(.*\)"/\1/p' "$KBUILD/.config")
	got=$(rustc --version 2>/dev/null || true)
	[ "$got" = "$want" ] || die "the module needs the rustc that built your kernel:
  kernel built with: $want
  rustc in PATH:     ${got:-none}
Install that compiler (on Arch: the 'rust' package, which replaces rustup)."
	have "${BINDGEN:-bindgen}" || die "bindgen not found: it generates the module's ALSA bindings.
Install it (Arch: rust-bindgen; Debian/Ubuntu: bindgen; Fedora: bindgen-cli) with libclang."
	# The kernel's Rust API changes every release; the module follows 7.3's.
	kv=$(sed -n 's/^VERSION = //p; s/^PATCHLEVEL = //p' "$KBUILD/Makefile" | paste -sd.)
	[ "$kv" = 7.3 ] || warn "the module is written for the Rust API of Linux 7.3; your kernel is $kv, so the build may fail (for 7.2, use commit 55c5157)"
}

# --------------------------------------------------------------- distro detect
distro_id() {
	if [ -r /etc/os-release ]; then
		# shellcheck disable=SC1091
		. /etc/os-release
		echo "${ID:-} ${ID_LIKE:-}"
	fi
}

# Echo the kernel-headers package name for the running kernel per pkg manager.
kernel_headers_pkg() {
	case "$1" in
	pacman)
		# Arch: headers pkg is <kernel-flavour>-headers, derived from uname.
		case "$KREL" in
		*-rt*)        echo "linux-rt-headers" ;;
		*-lts*)       echo "linux-lts-headers" ;;
		*-zen*)       echo "linux-zen-headers" ;;
		*-hardened*)  echo "linux-hardened-headers" ;;
		*)            echo "linux-headers" ;;
		esac ;;
	apt)     echo "linux-headers-$KREL" ;;
	dnf|yum) echo "kernel-devel-$KREL" ;;
	zypper)  echo "kernel-devel kernel-default-devel" ;;
	apk)     echo "linux-headers" ;;
	xbps)    echo "linux-headers" ;;
	esac
}

# Detect the package manager and set PM + the dependency package list (DEPS).
detect_pm() {
	if   have pacman; then PM=pacman
	elif have apt-get; then PM=apt
	elif have dnf;    then PM=dnf
	elif have yum;    then PM=yum
	elif have zypper; then PM=zypper
	elif have apk;    then PM=apk
	elif have xbps-install; then PM=xbps
	else PM=unknown; fi

	KH=$(kernel_headers_pkg "$PM")
	case "$PM" in
	pacman) DEPS="base-devel dkms alsa-lib $KH" ;;
	apt)    DEPS="build-essential dkms pkg-config libasound2-dev $KH" ;;
	dnf|yum) DEPS="gcc make dkms pkgconf-pkg-config alsa-lib-devel $KH" ;;
	zypper) DEPS="gcc make dkms pkg-config alsa-devel $KH" ;;
	apk)    DEPS="build-base dkms pkgconf alsa-lib-dev $KH" ;;
	xbps)   DEPS="base-devel dkms pkg-config alsa-lib-devel $KH" ;;
	unknown) DEPS="" ;;
	esac
	# The module's ALSA bindings are generated by bindgen, which needs libclang.
	case "$PM" in
	pacman) DEPS="$DEPS rust-bindgen clang" ;;
	apt)    DEPS="$DEPS bindgen clang" ;;
	dnf|yum) DEPS="$DEPS bindgen-cli clang" ;;
	zypper|xbps) DEPS="$DEPS rust-bindgen clang" ;;
	apk)    DEPS="$DEPS rust-bindgen clang-dev" ;;
	esac
	# The tools are Rust. Keep an existing toolchain (rustup's included,
	# which the distro package would conflict with); otherwise add Cargo.
	if ! have cargo; then
		case "$PM" in
		pacman) DEPS="$DEPS rust" ;;
		apt|dnf|yum|zypper|apk|xbps) DEPS="$DEPS cargo" ;;
		esac
	fi
}

install_deps() {
	[ "$DO_DEPS" -eq 1 ] || { log "skipping dependency install (--no-deps)"; return; }
	if [ "$PM" = unknown ]; then
		warn "unrecognised distro: install these yourself, then rerun with --no-deps:"
		warn "  gcc/make, kernel headers for $KREL, alsa-lib dev, dkms, pkg-config, the rustc that built your kernel, bindgen + libclang, Cargo"
		return
	fi
	[ "$NONINTERACTIVE" -eq 1 ] && \
		log "piped/non-interactive run -> installing packages without prompting"
	log "installing dependencies via $PM: $DEPS"
	y=""; [ "$ASSUME_YES" -eq 1 ] && y="-y"
	case "$PM" in
	pacman) $SUDO pacman -S --needed ${y:+--noconfirm} $DEPS ;;
	apt)    $SUDO apt-get update && $SUDO apt-get install $y $DEPS ;;
	dnf)    $SUDO dnf install $y $DEPS ;;
	yum)    $SUDO yum install $y $DEPS ;;
	zypper) $SUDO zypper install ${y:+-y} $DEPS ;;
	apk)    $SUDO apk add $DEPS ;;
	xbps)   $SUDO xbps-install ${y:+-y} $DEPS ;;
	esac || warn "dependency install reported an error; continuing (deps may already be present)"
}

# --------------------------------------------------------------------- actions
build_tools() {
	have cargo || die "cargo not found: the tools are Rust. Install Cargo (or rustup) and re-run"
	log "building userspace tools (Rust)"
	make tools
	log "installing tools to /usr/local/bin"
	$SUDO install -m0755 tools/target/release/motu424-probe /usr/local/bin/ 2>/dev/null || \
		warn "motu424-probe not installed"
	if [ -x tools/target/release/motu424-ctl ]; then
		$SUDO install -m0755 tools/target/release/motu424-ctl /usr/local/bin/
	else
		warn "motu424-ctl not built (alsa-lib dev missing) - mixer app unavailable"
	fi
	# The GUI (cuemix-studio, Rust/egui) takes a few minutes to compile, so
	# it is only built with --gui.
	if [ "$WANT_GUI" -eq 1 ]; then
		log "building the GUI (cuemix-studio)"
		make gui
		$SUDO install -m0755 tools/target/release/cuemix-studio /usr/local/bin/
		$SUDO install -Dm0644 tools/cuemix-studio/cuemix-studio.desktop \
			/usr/local/share/applications/cuemix-studio.desktop 2>/dev/null || true
	else
		log "GUI not built: ./install.sh --gui builds and installs cuemix-studio"
	fi
}

install_dkms() {
	have dkms || { warn "dkms not found; falling back to in-tree build"; USE_DKMS=0; return; }
	require_headers
	require_rust_kernel
	SRC="/usr/src/$PKG-$VER"
	log "installing module via DKMS ($PKG/$VER)"
	$SUDO rm -rf "$SRC"
	$SUDO install -d "$SRC"
	$SUDO cp dkms.conf "$SRC/"
	$SUDO cp -r kernel "$SRC/"
	$SUDO dkms remove "$PKG/$VER" --all >/dev/null 2>&1 || true
	$SUDO dkms add "$PKG/$VER"
	$SUDO dkms build "$PKG/$VER"
	$SUDO dkms install --force "$PKG/$VER"
}

install_intree() {
	require_headers
	require_rust_kernel
	log "building + installing module in-tree (no DKMS)"
	make module
	$SUDO make install    # modules_install + depmod
}

load_module() {
	[ "$DO_LOAD" -eq 1 ] || { log "not loading module (--no-load)"; return; }
	$SUDO depmod -a || true
	log "loading module"
	if $SUDO modprobe "$PKG" 2>/dev/null; then :; else
		warn "modprobe failed (module may not be in the modules tree); trying insmod"
		[ -f "kernel/$PKG.ko" ] && $SUDO insmod "kernel/$PKG.ko" || \
			warn "could not load $PKG; check 'dmesg'"
	fi
}

uninstall() {
	log "uninstalling $PKG"
	$SUDO modprobe -r "$PKG" 2>/dev/null || $SUDO rmmod "$PKG" 2>/dev/null || true
	if have dkms; then $SUDO dkms remove "$PKG/$VER" --all 2>/dev/null || true; fi
	$SUDO rm -rf "/usr/src/$PKG-$VER"
	# A --no-dkms install: kbuild puts external modules in updates/.
	$SUDO rm -f "/lib/modules/$KREL/updates/$PKG.ko" "/lib/modules/$KREL/updates/$PKG.ko".*
	$SUDO rm -f /usr/local/bin/motu424-probe /usr/local/bin/motu424-ctl \
		/usr/local/bin/cuemix-studio \
		/usr/local/share/applications/cuemix-studio.desktop \
		/usr/local/bin/motu424-gui \
		/usr/local/share/applications/motu424-gui.desktop
	$SUDO depmod -a || true
	log "done. (Module source in this repo was left untouched.)"
}

# ------------------------------------------------------------------------- main
if [ "$UNINSTALL" -eq 1 ]; then uninstall; exit 0; fi

detect_pm
install_deps

if [ "$TOOLS_ONLY" -eq 1 ]; then
	build_tools
	log "tools only: done."
	exit 0
fi

if [ "$USE_DKMS" -eq 1 ]; then install_dkms; fi
if [ "$USE_DKMS" -ne 1 ]; then install_intree; fi
build_tools
load_module

cat <<EOF

$(printf '\033[1;32m==> motu424 installed.\033[0m')

Next steps:
  • Check it came up:   dmesg | tail    (look for the ALSA card registration)
  • List the card:      aplay -l  /  arecord -l
  • Manage (CLI):       motu424-ctl            (CueMix-style status)
                        motu424-ctl list
  • Manage (GUI):       cuemix-studio          (built with --gui)
  • Remove everything:  ./install.sh --uninstall

Firmware: the PCI-424 needs two MOTU images the driver loads at every start.
They are not shipped. Extract them from your own MOTUAW.sys and install them:
    tools/target/release/extract-firmware path/to/MOTUAW.sys
    sudo install -Dm644 vendor/firmware/pci424-serial-container.bin \\
        /lib/firmware/motu424/pci424-serial-container.bin
    sudo install -Dm644 vendor/firmware/pci424-program.bin \\
        /lib/firmware/motu424/pci424-program.bin
Then reload the module (see README "Firmware" and docs/fpga-upload.md).
EOF
