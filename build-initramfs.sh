#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Assemble out/initrd.img (gzip'ed newc cpio) and copy out/vmlinuz.
#
# Usage: ./build-initramfs.sh [-h]
#
# Contents of the initramfs:
#   /init                    initramfs/init, the whole in-guest test
#   busybox-static (armhf)   shell and applets
#   mtd-utils (armhf)        ubiformat, ubiattach, ... plus glibc's loader and libc
#   /usr/bin/fsync           GNU coreutils' sync: fsync(2) of files AND directories
#                            (Debian's busybox has no fsync applet and its sync
#                            takes no file arguments)
#   stock Debian modules     GUEST_MODULES from config.sh, decompressed
#   simmlc.ko, mlcguard.ko   from out/modules (build-modules.sh)
# The file list of the result is written to out/initramfs-contents.txt.
set -euo pipefail
. "$(dirname "$0")/config.sh"

case ${1:-} in
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac
need_tools cpio fakeroot gzip xz "${CROSS_COMPILE}readelf" "${CROSS_COMPILE}objcopy"

STAGE=$BUILD/initramfs
BB=$DL/busybox-static-armhf/x/usr/bin/busybox
MTDU=$DL/mtd-utils-armhf/x/usr/sbin
LIBC=$DL/libc6-armhf/x/usr/lib/arm-linux-gnueabihf
MTD_TOOLS="ubiformat ubiattach ubidetach ubimkvol ubirmvol ubinfo mtdinfo nanddump flash_erase"
GNUSYNC=$DL/coreutils-armhf/x/usr/bin/sync
LIBDIR=usr/lib/arm-linux-gnueabihf

for m in simmlc mlcguard; do
	[ -f "$OUT/modules/$m.ko" ] || die "out/modules/$m.ko missing - run ./build-modules.sh"
done
for f in "$BB" "$GNUSYNC" "$LIBC/libc.so.6" "$LIBC/ld-linux-armhf.so.3" "$VMLINUZ_SRC"; do
	[ -f "$f" ] || die "$f missing - run ./fetch-debs.sh"
done

rm -rf "${STAGE:?}"
mkdir -p "$STAGE"/{bin,sbin,usr/bin,usr/sbin,"$LIBDIR",proc,sys,dev,mnt,tmp,etc,root}
ln -s usr/lib "$STAGE/lib"
install -m 755 "$BB" "$STAGE/bin/busybox"
ln -s busybox "$STAGE/bin/sh"
install -m 755 "$QDIR/initramfs/init" "$STAGE/init"

for t in $MTD_TOOLS; do
	install -m 755 "$MTDU/$t" "$STAGE/usr/sbin/$t"
done
install -m 755 "$GNUSYNC" "$STAGE/usr/bin/fsync"
install -m 755 "$LIBC/ld-linux-armhf.so.3" "$STAGE/$LIBDIR/"
install -m 644 "$LIBC/libc.so.6" "$STAGE/$LIBDIR/"
ln -s arm-linux-gnueabihf/ld-linux-armhf.so.3 "$STAGE/usr/lib/ld-linux-armhf.so.3"

# every NEEDED library of the dynamically linked tools must be in the image
for t in $MTD_TOOLS ../bin/fsync; do
	"${CROSS_COMPILE}readelf" -d "$STAGE/usr/sbin/$t" |
		sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' |
		while read -r lib; do
			[ -e "$STAGE/$LIBDIR/$lib" ] || die "${t##*/} needs $lib, which is not in the initramfs"
		done
done

MD=$STAGE/usr/lib/modules/$KVER
mkdir -p "$MD"
: >"$MD/load-order"
for m in $GUEST_MODULES; do
	b=${m##*/}
	xz -dc "$IMG_MODDIR/$m.ko.xz" >"$MD/$b.ko"
	echo "$b" >>"$MD/load-order"
done
install -m 644 "$OUT/modules/simmlc.ko" "$OUT/modules/mlcguard.ko" "$MD/"

# every module must carry the vermagic of the kernel we boot
for k in "$MD"/*.ko; do
	vm=$("${CROSS_COMPILE}objcopy" -O binary --only-section=.modinfo "$k" /dev/stdout |
		tr '\0' '\n' | sed -n 's/^vermagic=//p')
	case $vm in
	"$KVER "*) ;;
	*) die "vermagic mismatch in ${k##*/}: '$vm'" ;;
	esac
done

cp "$VMLINUZ_SRC" "$OUT/vmlinuz"
cp "$IMG_ROOT/boot/config-$KVER" "$OUT/config-$KVER"
# fakeroot only fakes ownership and the two device nodes inside the archive;
# nothing is created outside build/.
(
	cd "$STAGE"
	fakeroot -- sh -c 'mknod -m 600 dev/console c 5 1 && mknod -m 666 dev/null c 1 3 &&
		find . -mindepth 1 | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0'
) | gzip -9n >"$OUT/initrd.img.part"
mv "$OUT/initrd.img.part" "$OUT/initrd.img"

gzip -dc "$OUT/initrd.img" | cpio --quiet -itv 2>/dev/null >"$OUT/initramfs-contents.txt"
echo "initrd: $(stat -c %s "$OUT/initrd.img") bytes compressed, $(gzip -dc "$OUT/initrd.img" | wc -c) bytes uncompressed, $(wc -l <"$OUT/initramfs-contents.txt") entries"
echo "kernel: out/vmlinuz ($(stat -c %s "$OUT/vmlinuz") bytes, $KVER)"
