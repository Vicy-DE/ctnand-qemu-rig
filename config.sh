# shellcheck shell=bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Shared settings of the ctnand QEMU power-cut rig. Sourced by every script;
# not executable on its own. Everything is derived from the location of this
# file, so the checkout can live anywhere.

QDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ---- pinned Debian kernel -------------------------------------------------
# Debian 13 (trixie-security) kernel ABI used for the image, the headers, the
# kbuild host tools and the stock modules. The package list with its sha256
# pins is in fetch-debs.sh; README.md explains how to move to a newer version.
KABI=6.12.121+deb13
KVER=${KABI}-armmp          # uname -r inside the guest
DEBVER=6.12.121-1

# ---- directories (all generated, all gitignored) --------------------------
DL=$QDIR/dl                 # downloads: one subdir per package, extracted to <subdir>/x
KDIR_ROOT=$QDIR/kdir        # assembled Debian module build tree (usr/src + usr/lib)
KDIR=$KDIR_ROOT/usr/src/linux-headers-$KVER
OUT=$QDIR/out               # vmlinuz, initrd.img, built modules, build logs
BUILD=$QDIR/build           # scratch: copies of module sources, initramfs staging
RUNS=$QDIR/runs             # campaign output (disk image, per-boot logs, summary)

CROSS_COMPILE=${CROSS_COMPILE:-arm-linux-gnueabihf-}
KCC=${CROSS_COMPILE}gcc     # any recent gcc works; Debian used gcc-14 (see README)

# ---- module under test: mlcguard ------------------------------------------
# Source selection, first match wins:
#   1. $MLCGUARD_SRC            explicit override (any directory with a Kbuild)
#   2. ../mlcguard              sibling checkout (the umbrella repo layout)
#   3. dl/mlcguard-<commit>     pinned commit, fetched by fetch-mlcguard.sh
# The sources are only ever read: builds happen on a copy in build/mlcguard.
MLCGUARD_REPO=${MLCGUARD_REPO:-https://github.com/Vicy-DE/mlcguard}
MLCGUARD_COMMIT=${MLCGUARD_COMMIT:-7d42402b4544f3d43e5bf4d19e76a5932a2f51b7}
MLCGUARD_CACHE=$DL/mlcguard-$MLCGUARD_COMMIT
if [ -n "${MLCGUARD_SRC:-}" ]; then
	MLCGUARD_ORIGIN=override
elif [ -f "$QDIR/../mlcguard/Kbuild" ]; then
	MLCGUARD_SRC=$(cd "$QDIR/../mlcguard" && pwd)
	MLCGUARD_ORIGIN=sibling
else
	MLCGUARD_SRC=$MLCGUARD_CACHE
	MLCGUARD_ORIGIN=pinned
fi

IMG_ROOT=$DL/linux-image-armmp/x
IMG_MODDIR=$IMG_ROOT/usr/lib/modules/$KVER/kernel
VMLINUZ_SRC=$IMG_ROOT/boot/vmlinuz-$KVER

# Stock Debian modules needed in the guest, in load order (dependencies first).
GUEST_MODULES="drivers/virtio/virtio_mmio drivers/block/virtio_blk lib/crc16 lib/zlib_deflate/zlib_deflate crypto/deflate crypto/zstd drivers/mtd/ubi/ubi fs/ubifs/ubifs"

die() {
	echo "ERROR: $*" >&2
	exit 1
}

# need_tools TOOL...: fail with one clear message naming every missing tool.
need_tools() {
	local t missing=
	for t in "$@"; do
		command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
	done
	[ -z "$missing" ] || die "missing host tool(s):$missing (see README.md, Prerequisites)"
}

# usage: print the help of the calling script, which is its leading comment
# block (after the shebang, the SPDX line and one separator line).
usage() {
	sed -n '4,/^[^#]/{/^#/!d;s/^# \{0,1\}//;p}' "$0"
}

kmake() {
	make -C "$KDIR" ARCH=arm CROSS_COMPILE="$CROSS_COMPILE" CC="$KCC" "$@"
}

# ---- QEMU -----------------------------------------------------------------
QEMU=${QEMU:-qemu-system-arm}
QEMU_MACHINE=${QEMU_MACHINE:-virt}
# panic=-1 + -no-reboot: a panic ends the boot instead of hanging it.
# quiet: no kernel boot chatter on the emulated UART (/init restores the
#        console log level before it loads the first module).
# cryptomgr.notests: skip the crypto self-tests at algorithm registration;
#        under TCG they cost about 1.5 s per boot and test nothing of interest.
BASE_APPEND="console=ttyAMA0 panic=-1 oops=panic quiet cryptomgr.notests"

need_qemu() {
	if ! command -v "$QEMU" >/dev/null 2>&1; then
		echo "ERROR: $QEMU not found (Debian/Ubuntu package: qemu-system-arm)" >&2
		return 2
	fi
}

need_images() {
	local f
	for f in "$OUT/vmlinuz" "$OUT/initrd.img"; do
		if [ ! -f "$f" ]; then
			echo "ERROR: ${f#"$QDIR"/} missing - run 'make' first" >&2
			return 2
		fi
	done
}

# is_uint VALUE: true for a plain decimal number
is_uint() {
	case ${1:-} in '' | *[!0-9]*) return 1 ;; esac
}

# make_disk PATH BLOCKS: sparse image big enough for simmlc's default geometry
# (2 MiB of data per block) plus its metadata.
make_disk() {
	local mb=$(($2 * 2 + 16))
	mkdir -p "$(dirname "$1")"
	rm -f "$1"
	truncate -s "${mb}M" "$1"
}

# qemu_argv DISK APPEND: fill the QARGS array with the QEMU command line.
# cache=unsafe makes guest flushes cheap; that is safe here because the host
# never crashes: a "power cut" is a guest reset, and QEMU writes out
# everything the guest had completed before it exits.
qemu_argv() {
	QARGS=(-M "$QEMU_MACHINE" -cpu cortex-a15 -m 512 -nographic -no-reboot
		-kernel "$OUT/vmlinuz" -initrd "$OUT/initrd.img" -append "$2"
		-drive "if=none,id=nand,file=$1,format=raw,cache=unsafe"
		-device virtio-blk-device,drive=nand)
}
