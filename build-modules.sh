#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Build simmlc.ko and mlcguard.ko against the Debian KDIR and check their
# vermagic and symbol CRCs against the stock Debian kernel (tools/modcheck.py).
# Each module is built from a fresh copy of its sources under build/, so the
# source directories (mlcguard in particular) are never written to.
#
# Usage: ./build-modules.sh [-w] [-h] [MAKE-ARGS...]
#   -w          treat compiler warnings as failures
#   MAKE-ARGS   passed to kbuild, e.g. W=1
# Results: out/modules/*.ko, logs and source checksums in out/logs/.
set -euo pipefail
. "$(dirname "$0")/config.sh"

STRICT=0
while getopts "wh-:" o; do
	case $o in
	w) STRICT=1 ;;
	h) usage; exit 0 ;;
	-) [ "$OPTARG" = help ] && { usage; exit 0; }; usage >&2; exit 2 ;;
	*) usage >&2; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
EXTRA=("$@")

need_tools make "$KCC" "${CROSS_COMPILE}strip" xz python3
[ -f "$KDIR/Makefile" ] || die "no KDIR - run ./build-kdir.sh"
[ -f "$MLCGUARD_SRC/Kbuild" ] ||
	die "no mlcguard sources in $MLCGUARD_SRC (source: $MLCGUARD_ORIGIN) - run ./fetch-mlcguard.sh"

LOGS=$OUT/logs
mkdir -p "$OUT/modules" "$BUILD" "$LOGS"

# list_sources DIR: the files that make up a module, NUL-separated
list_sources() {
	(cd "$1" && find . -maxdepth 3 -type f \
		\( -name '*.c' -o -name '*.h' -o -name '*.S' -o -name Kbuild -o -name Makefile \) \
		! -name '*.mod.c' -print0 | LC_ALL=C sort -z)
}

total_warnings=0
build_one() { # name srcdir
	local name=$1 src=$2 dst=$BUILD/$1 log=$LOGS/build-$1.log rc=0 nwarn
	rm -rf "${dst:?}" "$OUT/modules/$name.ko"
	mkdir -p "$dst"
	list_sources "$src" | (cd "$src" && xargs -0 -r cp --parents -t "$dst")
	echo "== building $name.ko"
	kmake M="$dst" "${EXTRA[@]}" modules >"$log" 2>&1 || rc=$?
	nwarn=$(grep -c 'warning:' "$log" || true)
	total_warnings=$((total_warnings + nwarn))
	echo "   make rc=$rc, warnings=$nwarn (log: ${log#"$QDIR"/})"
	grep -E 'warning:|error:|ERROR' "$log" | head -n 40 || true
	[ "$rc" -eq 0 ] || return "$rc"
	[ -f "$dst/$name.ko" ] || { echo "   no $name.ko produced" >&2; return 1; }
	"${CROSS_COMPILE}strip" --strip-debug -o "$OUT/modules/$name.ko" "$dst/$name.ko"
	# record exactly which sources went into this module
	list_sources "$dst" | (cd "$dst" && xargs -0 -r sha256sum) >"$LOGS/$name-src.sha256"
}

build_one simmlc "$QDIR/simmlc" || die "simmlc build failed"
build_one mlcguard "$MLCGUARD_SRC" || die "mlcguard build failed"

# Where did mlcguard come from? Campaign logs quote this line.
{
	printf 'mlcguard source: %s' "$MLCGUARD_ORIGIN"
	if [ "$MLCGUARD_ORIGIN" = pinned ]; then
		printf ' commit %s' "$MLCGUARD_COMMIT"
	elif rev=$(git -C "$MLCGUARD_SRC" rev-parse --short=12 HEAD 2>/dev/null); then
		printf ' checkout at commit %s' "$rev"
		git -C "$MLCGUARD_SRC" diff --quiet HEAD -- 2>/dev/null || printf ' plus local changes'
	fi
	printf ', sources sha256 %s\n' "$(sha256sum <"$LOGS/mlcguard-src.sha256" | cut -c1-16)"
} >"$LOGS/mlcguard-origin.txt"
cat "$LOGS/mlcguard-origin.txt"

# ABI check against the stock ubi.ko shipped in the kernel image package
REF=$BUILD/ref-ubi.ko
xz -dc "$IMG_MODDIR/drivers/mtd/ubi/ubi.ko.xz" >"$REF"
python3 -I "$QDIR/tools/modcheck.py" --symvers "$KDIR/Module.symvers" --ref "$REF" \
	"$OUT/modules/simmlc.ko" "$OUT/modules/mlcguard.ko" | tee "$LOGS/modcheck.log" ||
	die "module ABI check failed"

echo "modules built: $total_warnings compiler warning(s)"
if [ "$STRICT" = 1 ] && [ "$total_warnings" -ne 0 ]; then
	die "warnings are treated as failures (-w)"
fi
