#!/bin/bash
# Build simmlc.ko (and mlcguard.ko if its sources exist) against the Debian
# KDIR, then check vermagic + modversions against the stock Debian kernel.
# mlcguard sources are copied to build/mlcguard first: we never write into
# the mlcguard source directory.
#
# Usage: ./build-modules.sh [W=1]
set -euo pipefail
. "$(dirname "$0")/config.sh"

[ -f "$KDIR/Makefile" ] || { echo "no KDIR - run ./build-kdir.sh" >&2; exit 1; }
EXTRA=("$@")
mkdir -p "$OUT/modules" "$BUILD"
LOGS=$OUT/logs
mkdir -p "$LOGS"

build_one() { # name srcdir
	local name=$1 src=$2 dst=$BUILD/$1 log=$LOGS/build-$1.log
	rm -rf "${dst:?}"
	mkdir -p "$dst"
	# sources only (no build products from elsewhere)
	(cd "$src" && find . -maxdepth 3 -type f \( -name '*.c' -o -name '*.h' -o -name 'Kbuild' -o -name 'Makefile' -o -name '*.S' \) ! -name '*.mod.c' -print0 |
		xargs -0 -r cp --parents -t "$dst")
	echo "== building $name ($src -> $dst)"
	set +e
	kmake M="$dst" "${EXTRA[@]}" modules >"$log" 2>&1
	local rc=$?
	set -e
	local nwarn
	nwarn=$(grep -c -E 'warning:' "$log" || true)
	echo "   make rc=$rc, warnings=$nwarn (log: $log)"
	grep -E 'warning:|error:|ERROR' "$log" | head -40 || true
	[ $rc -eq 0 ] || return $rc
	local ko
	ko=$(find "$dst" -maxdepth 1 -name '*.ko' | head -1)
	[ -n "$ko" ] || { echo "   no .ko produced" >&2; return 1; }
	"${CROSS_COMPILE}strip" --strip-debug -o "$OUT/modules/$(basename "$ko")" "$ko"
	# record exactly which sources went into this module
	(cd "$dst" && find . -maxdepth 3 -type f \( -name '*.c' -o -name '*.h' -o -name 'Kbuild' -o -name 'Makefile' \) ! -name '*.mod.c' -print0 |
		LC_ALL=C sort -z | xargs -0 sha256sum) >"$LOGS/$name-src.sha256"
	ls -l "$OUT/modules/$(basename "$ko")"
}

rc_sim=0; rc_guard=skipped
build_one simmlc "$QDIR/simmlc" || rc_sim=$?

if [ -f "$MLCGUARD_SRC/Kbuild" ] || [ -f "$MLCGUARD_SRC/Makefile" ]; then
	rc_guard=0
	build_one mlcguard "$MLCGUARD_SRC" || rc_guard=$?
else
	rm -f "$OUT/modules/mlcguard.ko"
	echo "== mlcguard: no sources at $MLCGUARD_SRC (skipped)"
fi

# ABI check against the stock ubi.ko shipped in the image package
REF=$BUILD/ref-ubi.ko
xz -dc "$IMG_MODDIR/drivers/mtd/ubi/ubi.ko.xz" >"$REF"
mods=()
for m in "$OUT"/modules/*.ko; do [ -f "$m" ] && mods+=("$m"); done
if [ ${#mods[@]} -gt 0 ]; then
	python3 -I "$QDIR/tools/modcheck.py" --symvers "$KDIR/Module.symvers" --ref "$REF" "${mods[@]}" | tee "$LOGS/modcheck.log"
fi
echo "simmlc build rc=$rc_sim, mlcguard build rc=$rc_guard"
[ "$rc_sim" = 0 ]
