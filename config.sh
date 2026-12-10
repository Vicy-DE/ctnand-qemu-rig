# shellcheck shell=bash
# Shared settings for the ctnand QEMU power-cut rig. Sourced by the other scripts.

QDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Debian trixie(-security) kernel ABI used for image, headers, kbuild and modules.
KABI=6.12.121+deb13
KVER=${KABI}-armmp          # uname -r inside the guest
DEBVER=6.12.121-1

DL=$QDIR/dl                 # downloads: one subdir per package, extracted to <subdir>/x
KDIR_ROOT=$QDIR/kdir        # assembled Debian build tree (usr/src + usr/lib)
KDIR=$KDIR_ROOT/usr/src/linux-headers-$KVER
OUT=$QDIR/out               # vmlinuz, initrd.img, built modules
BUILD=$QDIR/build           # scratch build dirs (copy of mlcguard sources, initramfs staging)

CROSS_COMPILE=arm-linux-gnueabihf-
KCC=${CROSS_COMPILE}gcc     # Ubuntu gcc 15; Debian used gcc-14 (see README)

# The module under test lives outside this directory and is never written to.
MLCGUARD_SRC=${MLCGUARD_SRC:-$(cd "$QDIR/../.." && pwd)/mlcguard}

IMG_MODDIR=$DL/linux-image-armmp/x/usr/lib/modules/$KVER/kernel
VMLINUZ_SRC=$DL/linux-image-armmp/x/boot/vmlinuz-$KVER

# Debian modules needed in the guest, in load order (deps first).
GUEST_MODULES="drivers/virtio/virtio_mmio drivers/block/virtio_blk lib/crc16 lib/zlib_deflate/zlib_deflate crypto/deflate crypto/zstd drivers/mtd/ubi/ubi fs/ubifs/ubifs"

kmake() {
	make -C "$KDIR" ARCH=arm CROSS_COMPILE="$CROSS_COMPILE" CC="$KCC" "$@"
}

# ---- QEMU ----------------------------------------------------------------
QEMU=${QEMU:-qemu-system-arm}
QEMU_MACHINE=${QEMU_MACHINE:-virt}
BASE_APPEND="console=ttyAMA0 panic=-1 oops=panic"

need_qemu() {
	if ! command -v "$QEMU" >/dev/null 2>&1; then
		echo "ERROR: $QEMU not found. Install it with:  sudo apt install qemu-system-arm" >&2
		return 2
	fi
}

need_images() {
	local f
	for f in "$OUT/vmlinuz" "$OUT/initrd.img"; do
		[ -f "$f" ] || { echo "ERROR: $f missing - run ./build-all.sh" >&2; return 1; }
	done
}

# disk image big enough for simmlc with BLOCKS x 2 MiB (default geometry) + metadata
make_disk() { # path blocks
	local mb=$(($2 * 2 + 16))
	mkdir -p "$(dirname "$1")"
	rm -f "$1"
	truncate -s "${mb}M" "$1"
}

# fills the QARGS array: qemu_argv <disk> <kernel append>
qemu_argv() {
	QARGS=(-M "$QEMU_MACHINE" -cpu cortex-a15 -m 512 -nographic -no-reboot
		-kernel "$OUT/vmlinuz" -initrd "$OUT/initrd.img" -append "$2"
		-drive "if=none,id=nand,file=$1,format=raw,cache=unsafe"
		-device virtio-blk-device,drive=nand)
}
