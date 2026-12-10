#!/bin/bash
# Assemble a Debian-identical out-of-tree module build tree (KDIR) from the
# extracted linux-headers-*-armmp (armhf), linux-headers-*-common (all) and
# linux-kbuild-* (amd64 host tools) packages. Mirrors Debian's /usr layout so
# the packages' relative symlinks (scripts, tools) resolve unchanged.
set -euo pipefail
. "$(dirname "$0")/config.sh"

for p in linux-headers-armmp linux-headers-common linux-kbuild-amd64; do
	[ -d "$DL/$p/x" ] || { echo "missing $DL/$p/x - run ./fetch-debs.sh" >&2; exit 1; }
done

rm -rf "${KDIR_ROOT:?}"
mkdir -p "$KDIR_ROOT/usr/src" "$KDIR_ROOT/usr/lib"
cp -a "$DL/linux-headers-armmp/x/usr/src/linux-headers-$KVER" "$KDIR_ROOT/usr/src/"
cp -a "$DL/linux-headers-common/x/usr/src/linux-headers-$KABI-common" "$KDIR_ROOT/usr/src/"
cp -a "$DL/linux-kbuild-amd64/x/usr/lib/linux-kbuild-$KABI" "$KDIR_ROOT/usr/lib/"

# Debian's flavour Makefile includes the common tree by absolute /usr/src path;
# point it at our copy instead (relative to the flavour dir = make -C target).
sed -i "s|^include /usr/src/linux-headers-$KABI-common/Makefile\$|include \$(dir \$(lastword \$(MAKEFILE_LIST)))../linux-headers-$KABI-common/Makefile|" "$KDIR/Makefile"
grep -q "^include \$(dir" "$KDIR/Makefile" || { echo "Makefile include rewrite failed" >&2; exit 1; }

# Sanity: host tools must run here, config must match the kernel image.
fixdep_out=$("$KDIR/scripts/basic/fixdep" 2>&1 || true)
case $fixdep_out in *Usage*) ;; *) echo "fixdep does not run on this host: $fixdep_out" >&2; exit 1 ;; esac
if [ -f "$DL/linux-image-armmp/x/boot/config-$KVER" ]; then
	for opt in CONFIG_MODVERSIONS CONFIG_CC_VERSION_TEXT CONFIG_GCC_PLUGINS CONFIG_STACKPROTECTOR_PER_TASK CONFIG_FUNCTION_TRACER; do
		a=$(grep -E "^($opt=|# $opt is not set)" "$DL/linux-image-armmp/x/boot/config-$KVER" || true)
		b=$(grep -E "^($opt=|# $opt is not set)" "$KDIR/.config" || true)
		[ "$a" = "$b" ] || { echo "config mismatch image vs headers: '$a' vs '$b'" >&2; exit 1; }
	done
fi
echo "KDIR ready: $KDIR"
grep -E '^(CONFIG_CC_VERSION_TEXT|CONFIG_MODVERSIONS|CONFIG_MODULE_SIG|CONFIG_MODULE_SIG_FORCE)=' "$KDIR/.config" || true
