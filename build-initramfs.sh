#!/bin/bash
# Assemble out/initrd.img (gzip'ed newc cpio) and out/vmlinuz:
#   busybox-static (armhf), mtd-utils UBI tools + glibc loader/libc (armhf),
#   Debian modules (virtio_mmio, virtio_blk, crc16, zlib_deflate, deflate,
#   zstd, ubi, ubifs; decompressed), simmlc.ko, mlcguard.ko (if built), /init,
#   and GNU coreutils' sync as /usr/bin/fsync (fsync(2) of files AND directories;
#   Debian's busybox has no fsync applet and its sync takes no FILE args).
set -euo pipefail
. "$(dirname "$0")/config.sh"

STAGE=$BUILD/initramfs
BB=$DL/busybox-static-armhf/x/usr/bin/busybox
MTDU=$DL/mtd-utils-armhf/x/usr/sbin
LIBC=$DL/libc6-armhf/x/usr/lib/arm-linux-gnueabihf
MTD_TOOLS="ubiformat ubiattach ubidetach ubimkvol ubirmvol ubinfo mtdinfo nanddump flash_erase"
GNUSYNC=$DL/coreutils-armhf/x/usr/bin/sync

[ -f "$OUT/modules/simmlc.ko" ] || { echo "simmlc.ko missing - run ./build-modules.sh" >&2; exit 1; }
for f in "$BB" "$GNUSYNC" "$LIBC/libc.so.6" "$LIBC/ld-linux-armhf.so.3" "$VMLINUZ_SRC"; do
	[ -f "$f" ] || { echo "missing $f - run ./fetch-debs.sh" >&2; exit 1; }
done

rm -rf "${STAGE:?}"
mkdir -p "$STAGE"/{bin,sbin,usr/bin,usr/sbin,usr/lib/arm-linux-gnueabihf,proc,sys,dev,mnt,tmp,etc,root}
ln -s usr/lib "$STAGE/lib"
install -m 755 "$BB" "$STAGE/bin/busybox"
ln -s busybox "$STAGE/bin/sh"
install -m 755 "$QDIR/initramfs/init" "$STAGE/init"

for t in $MTD_TOOLS; do install -m 755 "$MTDU/$t" "$STAGE/usr/sbin/$t"; done
install -m 755 "$GNUSYNC" "$STAGE/usr/bin/fsync"
install -m 755 "$LIBC/ld-linux-armhf.so.3" "$STAGE/usr/lib/arm-linux-gnueabihf/"
install -m 644 "$LIBC/libc.so.6" "$STAGE/usr/lib/arm-linux-gnueabihf/"
ln -s arm-linux-gnueabihf/ld-linux-armhf.so.3 "$STAGE/usr/lib/ld-linux-armhf.so.3"

# every NEEDED library of the dynamic tools must be present
for t in $MTD_TOOLS ../bin/fsync; do
	for lib in $("${CROSS_COMPILE}readelf" -d "$STAGE/usr/sbin/$t" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
		[ -e "$STAGE/usr/lib/arm-linux-gnueabihf/$lib" ] || { echo "$t needs $lib (missing)" >&2; exit 1; }
	done
done

MD=$STAGE/usr/lib/modules/$KVER
mkdir -p "$MD"
: >"$MD/load-order"
for m in $GUEST_MODULES; do
	b=$(basename "$m")
	xz -dc "$IMG_MODDIR/$m.ko.xz" >"$MD/$b.ko"
	echo "$b" >>"$MD/load-order"
done
install -m 644 "$OUT/modules/simmlc.ko" "$MD/"
if [ -f "$OUT/modules/mlcguard.ko" ]; then
	install -m 644 "$OUT/modules/mlcguard.ko" "$MD/"
	echo "including mlcguard.ko"
else
	echo "NOTE: mlcguard.ko not built - only rig.mode=direct|slcemu will work"
fi
# all modules must carry this kernel's vermagic
for k in "$MD"/*.ko; do
	vm=$("${CROSS_COMPILE}objcopy" -O binary --only-section=.modinfo "$k" /dev/stdout | tr '\0' '\n' | sed -n 's/^vermagic=//p')
	case "$vm" in "$KVER "*) ;; *) echo "vermagic mismatch in $k: '$vm'" >&2; exit 1 ;; esac
done

mkdir -p "$OUT"
cp "$VMLINUZ_SRC" "$OUT/vmlinuz"
cp "$DL/linux-image-armmp/x/boot/config-$KVER" "$OUT/config-$KVER"
(
	cd "$STAGE"
	fakeroot -- sh -c 'mknod -m 600 dev/console c 5 1 && mknod -m 666 dev/null c 1 3 &&
		find . -mindepth 1 | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0'
) | gzip -9n >"$OUT/initrd.img"

gzip -dc "$OUT/initrd.img" | cpio --quiet -itv 2>/dev/null >"$OUT/initramfs-contents.txt"
echo "initrd: $(stat -c %s "$OUT/initrd.img") bytes compressed, $(gzip -dc "$OUT/initrd.img" | wc -c) bytes uncompressed, $(wc -l <"$OUT/initramfs-contents.txt") entries"
echo "kernel: $OUT/vmlinuz ($(stat -c %s "$OUT/vmlinuz") bytes, $KVER)"
