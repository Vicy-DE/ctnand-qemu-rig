#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Assemble the out-of-tree module build tree (KDIR) for the Debian kernel from
# three extracted packages: linux-headers-*-armmp (armhf), linux-headers-*-common
# (all) and linux-kbuild-* (amd64 host tools). The result mirrors Debian's /usr
# layout under kdir/, so the packages' relative symlinks resolve unchanged.
#
# Usage: ./build-kdir.sh [-f] [-h]
#   -f   rebuild even if kdir/ is already assembled for this kernel version
set -euo pipefail
. "$(dirname "$0")/config.sh"

FORCE=0
case ${1:-} in
-f) FORCE=1 ;;
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac

STAMP=$KDIR_ROOT/.stamp
if [ "$FORCE" = 0 ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$KVER $DEBVER" ]; then
	echo "KDIR up to date: ${KDIR#"$QDIR"/}"
	exit 0
fi

for p in linux-headers-armmp linux-headers-common linux-kbuild-amd64 linux-image-armmp; do
	[ -d "$DL/$p/x" ] || die "dl/$p/x missing - run ./fetch-debs.sh"
done

rm -rf "${KDIR_ROOT:?}"
mkdir -p "$KDIR_ROOT/usr/src" "$KDIR_ROOT/usr/lib"
cp -a "$DL/linux-headers-armmp/x/usr/src/linux-headers-$KVER" "$KDIR_ROOT/usr/src/"
cp -a "$DL/linux-headers-common/x/usr/src/linux-headers-$KABI-common" "$KDIR_ROOT/usr/src/"
cp -a "$DL/linux-kbuild-amd64/x/usr/lib/linux-kbuild-$KABI" "$KDIR_ROOT/usr/lib/"

# Debian's flavour Makefile includes the common tree by its absolute /usr/src
# path. Point it at our copy, relative to the flavour dir (the make -C target).
sed -i "s|^include /usr/src/linux-headers-$KABI-common/Makefile\$|include \$(dir \$(lastword \$(MAKEFILE_LIST)))../linux-headers-$KABI-common/Makefile|" "$KDIR/Makefile"
grep -q "^include \$(dir" "$KDIR/Makefile" || die "could not rewrite the include in $KDIR/Makefile"

# Sanity: the kbuild host tools must run here ...
fixdep_out=$("$KDIR/scripts/basic/fixdep" 2>&1 || true)
case $fixdep_out in
*Usage*) ;;
*) die "kbuild host tools do not run on this machine (x86-64 expected): $fixdep_out" ;;
esac
# ... and the headers must describe the kernel image we are going to boot.
IMG_CONFIG=$IMG_ROOT/boot/config-$KVER
[ -f "$IMG_CONFIG" ] || die "$IMG_CONFIG missing"
for opt in CONFIG_MODVERSIONS CONFIG_CC_VERSION_TEXT CONFIG_GCC_PLUGINS CONFIG_STACKPROTECTOR_PER_TASK CONFIG_FUNCTION_TRACER; do
	a=$(grep -E "^($opt=|# $opt is not set)" "$IMG_CONFIG" || true)
	b=$(grep -E "^($opt=|# $opt is not set)" "$KDIR/.config" || true)
	[ "$a" = "$b" ] || die "config mismatch between image and headers: '$a' vs '$b'"
done

echo "$KVER $DEBVER" >"$STAMP"
echo "KDIR ready: ${KDIR#"$QDIR"/}"
grep -E '^(CONFIG_CC_VERSION_TEXT|CONFIG_MODVERSIONS|CONFIG_MODULE_SIG|CONFIG_MODULE_SIG_FORCE)=' "$KDIR/.config" || true
