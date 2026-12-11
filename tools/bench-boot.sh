#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Measure the fixed cost of one rig boot: QEMU start, kernel boot, module
# load, UBI attach, UBIFS mount, volume read, manifest verification and a
# clean shutdown, with no workload (rig.iter=0). Every repetition boots a
# fresh copy of DISK, so the measured work is identical each time.
#
# Usage: tools/bench-boot.sh [-r REPS] [-a APPEND] [-m MODE] DISK
#   DISK        disk.img of a finished campaign (it is copied, never modified)
#   -r REPS     repetitions (default 5)
#   -a APPEND   base kernel command line instead of BASE_APPEND from config.sh,
#               to compare boot options
#   -m MODE     rig mode the disk was created with (default guard)
# Prints wall seconds per boot and the median.
set -euo pipefail
. "$(dirname "$0")/../config.sh"

REPS=5 APPEND=$BASE_APPEND MODE=guard
while getopts "r:a:m:h-:" o; do
	case $o in
	r) REPS=$OPTARG ;;
	a) APPEND=$OPTARG ;;
	m) MODE=$OPTARG ;;
	h) usage; exit 0 ;;
	-) [ "$OPTARG" = help ] && { usage; exit 0; }; usage >&2; exit 2 ;;
	*) usage >&2; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] && [ -f "$1" ] || { usage >&2; exit 2; }
is_uint "$REPS" && [ "$REPS" -ge 1 ] || die "REPS must be a positive number"
need_qemu
need_images

tmp=$(mktemp -d "${TMPDIR:-/tmp}/rig-bench.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
blocks=$((($(stat -c %s "$1") / 1048576 - 16) / 2))

echo "append: $APPEND"
for r in $(seq 1 "$REPS"); do
	cp --sparse=always "$1" "$tmp/disk.img"
	qemu_argv "$tmp/disk.img" "$APPEND rig.mode=$MODE rig.seed=1 rig.boot=0 rig.blocks=$blocks rig.iter=0"
	t0=$(date +%s%N)
	timeout -k 10 600 "$QEMU" "${QARGS[@]}" </dev/null >"$tmp/boot.log" 2>&1 || true
	ms=$((($(date +%s%N) - t0) / 1000000))
	grep -aq 'RIG: VERIFY PASS' "$tmp/boot.log" && grep -aq 'RIG: BOOT CLEAN-END' "$tmp/boot.log" ||
		die "boot $r did not verify and end cleanly: $(grep -a 'RIG: ' "$tmp/boot.log" | tail -n 3)"
	printf 'boot %d: %d.%03d s\n' "$r" $((ms / 1000)) $((ms % 1000))
	echo "$ms" >>"$tmp/ms"
done
med=$(sort -n "$tmp/ms" | sed -n "$(((REPS + 1) / 2))p")
printf 'median: %d.%03d s\n' $((med / 1000)) $((med % 1000))
