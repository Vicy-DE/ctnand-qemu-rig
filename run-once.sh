#!/bin/bash
# One interactive boot of the rig (console on this terminal; Ctrl-A x quits QEMU).
#
# Usage: ./run-once.sh [options] [-- extra kernel args]
#   -d DISK     disk image (default runs/once/disk.img; created if missing)
#   -f          recreate the disk image (fresh simulated NAND)
#   -m MODE     guard (default) | passthrough | direct | slcemu | slcpart
#   -s SEED     seed (default 1)
#   -c CUTMAX   random cut within the next CUTMAX ops (default 1500)
#   -N          no power cut: run a short workload, unmount, power off
#   -S          drop to a shell at the end of the boot instead of powering off
#   -b BLOCKS   simmlc blocks (default 128 = 256 MiB)
#   -t SECS     kill QEMU after SECS (default 0 = no limit)
# Example: ./run-once.sh -f -m slcemu -N
set -euo pipefail
. "$(dirname "$0")/config.sh"

DISK=$QDIR/runs/once/disk.img FRESHDISK=0 MODE=guard SEED=1 CUTMAX=1500 NOCUT=0 SHELLEND=0 BLOCKS=128 TMO=0
while getopts "d:fm:s:c:NSb:t:h" o; do
	case $o in
	d) DISK=$OPTARG ;;
	f) FRESHDISK=1 ;;
	m) MODE=$OPTARG ;;
	s) SEED=$OPTARG ;;
	c) CUTMAX=$OPTARG ;;
	N) NOCUT=1 ;;
	S) SHELLEND=1 ;;
	b) BLOCKS=$OPTARG ;;
	t) TMO=$OPTARG ;;
	*) sed -n '2,15p' "$0"; exit 1 ;;
	esac
done
shift $((OPTIND - 1))
[ "${1:-}" = -- ] && shift

need_qemu
need_images
if [ "$FRESHDISK" = 1 ] || [ ! -f "$DISK" ]; then
	make_disk "$DISK" "$BLOCKS"
	echo "created fresh disk $DISK"
fi

APPEND="$BASE_APPEND rig.mode=$MODE rig.seed=$SEED rig.boot=0 rig.cutmax=$CUTMAX rig.blocks=$BLOCKS"
[ "$NOCUT" = 1 ] && APPEND="$APPEND rig.nocut=1"
[ "$SHELLEND" = 1 ] && APPEND="$APPEND rig.shell=1"
[ $# -gt 0 ] && APPEND="$APPEND $*"
qemu_argv "$DISK" "$APPEND"
echo "+ $QEMU ${QARGS[*]}"
if [ "$TMO" -gt 0 ]; then
	exec timeout -k 5 "$TMO" "$QEMU" "${QARGS[@]}"
fi
exec "$QEMU" "${QARGS[@]}"
