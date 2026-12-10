#!/bin/bash
# Power-cut campaign: N consecutive QEMU boots on one persistent simulated NAND.
# Each boot verifies the data committed by earlier boots, then runs a workload
# until simmlc injects a power cut (emergency_restart -> QEMU exits, -no-reboot).
#
# Usage: ./run-campaign.sh [options] [-- extra kernel args]
#   -n BOOTS    number of boots (default 20)
#   -m MODE     guard (default) | passthrough | slcemu | slcpart | direct
#   -s SEED     base seed (default 1); boot i uses SEED*1000+i
#   -c CUTMAX   cut at a random op within the next CUTMAX program/erase ops (default 1500)
#   -b BLOCKS   simmlc blocks (default 128 = 256 MiB)
#   -t SECS     per-boot timeout (default 600)
#   -o DIR      output dir (default runs/<mode>-<timestamp>)
#   -r          reuse DIR/disk.img if it exists (continue a campaign)
#   -k          keep going after failures (default: stop at the first one)
#   -D          dry run: check inputs, create the disk, print the first QEMU command
# Exit: 0 all boots passed, 1 failure found, 2 setup problem (e.g. QEMU missing).
set -euo pipefail
. "$(dirname "$0")/config.sh"

BOOTS=20 MODE=guard SEED=1 CUTMAX=1500 BLOCKS=128 TMO=600 ODIR= REUSE=0 KEEP=0 DRY=0
while getopts "n:m:s:c:b:t:o:rkDh" o; do
	case $o in
	n) BOOTS=$OPTARG ;;
	m) MODE=$OPTARG ;;
	s) SEED=$OPTARG ;;
	c) CUTMAX=$OPTARG ;;
	b) BLOCKS=$OPTARG ;;
	t) TMO=$OPTARG ;;
	o) ODIR=$OPTARG ;;
	r) REUSE=1 ;;
	k) KEEP=1 ;;
	D) DRY=1 ;;
	*) sed -n '2,19p' "$0"; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
[ "${1:-}" = -- ] && shift
EXTRA="$*"

need_images || exit 2
[ "$DRY" = 1 ] || need_qemu || exit 2
ODIR=${ODIR:-$QDIR/runs/$MODE-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$ODIR"
DISK=$ODIR/disk.img
SUM=$ODIR/summary.tsv
if [ "$REUSE" = 1 ] && [ -f "$DISK" ]; then
	echo "reusing $DISK"
else
	make_disk "$DISK" "$BLOCKS"
	printf 'boot\tstatus\tverify\tcommits\tcut_op\tcut_damage\tguard_patches\tsecs\tnote\n' >"$SUM"
fi

append_for() { # boot index
	echo "$BASE_APPEND rig.mode=$MODE rig.seed=$((SEED * 1000 + $1)) rig.boot=$1 rig.cutmax=$CUTMAX rig.blocks=$BLOCKS${EXTRA:+ $EXTRA}"
}

if [ "$DRY" = 1 ]; then
	qemu_argv "$DISK" "$(append_for 1)"
	echo "dry run: disk $DISK ($(stat -c %s "$DISK") bytes, sparse)"
	printf '+ timeout -k 10 %s %s' "$TMO" "$QEMU"
	printf ' %q' "${QARGS[@]}"
	echo
	need_qemu || { echo "dry run: stopping cleanly (QEMU missing)"; exit 2; }
	echo "dry run: $(command -v "$QEMU") present; not starting it"
	exit 0
fi

echo "campaign: $BOOTS boots, mode=$MODE seed=$SEED cutmax=$CUTMAX blocks=$BLOCKS -> $ODIR"
prev_verified=-1 prev_commits=0 failed=0
n_pass=0 n_cut=0 n_clean=0 n_fail=0
for i in $(seq 1 "$BOOTS"); do
	log=$(printf '%s/boot-%03d.log' "$ODIR" "$i")
	qemu_argv "$DISK" "$(append_for "$i")"
	t0=$(date +%s)
	set +e
	timeout -k 10 "$TMO" "$QEMU" "${QARGS[@]}" </dev/null >"$log" 2>&1
	rc=$?
	set -e
	secs=$(($(date +%s) - t0))
	tr -d '\r' <"$log" >"$log.tmp" && mv "$log.tmp" "$log"

	verify_line=$(grep -a 'RIG: VERIFY ' "$log" | tail -n 1 || true)
	verified=$(sed -n 's/.*RIG: VERIFY PASS \([0-9][0-9]*\).*/\1/p' <<<"$verify_line")
	commits=$(grep -ac 'COMMIT [0-9]' "$log" || true)
	cut_op=$(sed -n 's/.*SIMMLC POWER CUT: emergency_restart after op #\([0-9]*\).*/\1/p' "$log" | tail -n 1)
	cut_damage=$(sed -n 's/.*SIMMLC CUT DAMAGE: \(.*\)/\1/p' "$log" | tail -n 1 | tr '\t' ' ')
	note=
	# mlcguard patches created/live as printed after verify (first stats block)
	patches=$(awk '/^MLCGUARD-STATS patches_created /{c=$3} /^MLCGUARD-STATS patches_live /{print c "/" $3; exit}' "$log")
	grep -aq 'RIG: VOLREAD ERROR' "$log" && note="volume read error (see log)"

	if grep -aq 'SIMMLC RULE VIOLATION' "$log"; then
		status=VIOLATION note=$(grep -a 'SIMMLC RULE VIOLATION' "$log" | head -n 1 | sed 's/.*VIOLATION: //')
	elif grep -aq 'RIG: VERIFY FAIL' "$log"; then
		status=VERIFY-FAIL note=$(sed -n 's/.*RIG: VERIFY FAIL //p' "$log" | head -n 1)
	elif grep -aq 'RIG: SETUP FAIL' "$log"; then
		status=SETUP-FAIL note=$(sed -n 's/.*RIG: SETUP FAIL //p' "$log" | head -n 1)
	elif grep -aq 'RIG: DIRECT RESULT' "$log"; then
		status=DIRECT note=$(sed -n 's/.*RIG: DIRECT RESULT: //p' "$log" | head -n 1)
	elif [ $rc -eq 124 ] || [ $rc -eq 137 ]; then
		status=TIMEOUT note="no exit within ${TMO}s"
	elif grep -aq 'Kernel panic' "$log"; then
		status=PANIC note=$(grep -a 'Kernel panic' "$log" | head -n 1)
	elif [ -n "$cut_op" ]; then
		status=CUT
	elif grep -aq 'RIG: BOOT CLEAN-END' "$log"; then
		status=CLEAN
	else
		status=UNKNOWN note="qemu rc=$rc, no rig marker"
	fi

	# Host-side cross-check: every C record whose fsync was reported on the
	# console in the previous boot must still be in the manifest now.
	if [ -n "$verified" ] && [ "$prev_verified" -ge 0 ]; then
		need=$((prev_verified + prev_commits))
		if [ "$verified" -lt "$need" ]; then
			status=VERIFY-FAIL note="manifest lost committed records: $verified < $need (prev $prev_verified + $prev_commits commits)"
		fi
	fi
	[ -n "$verified" ] && n_pass=$((n_pass + 1))

	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$status" "${verified:--}" "$commits" "${cut_op:--}" "${cut_damage:--}" "${patches:--}" "$secs" "$note" >>"$SUM"
	printf 'boot %3d  %-11s verify=%-5s commits=%-4s cut_op=%-5s patches=%-5s %3ss  %s\n' "$i" "$status" "${verified:--}" "$commits" "${cut_op:--}" "${patches:--}" "$secs" "${note:-$cut_damage}"

	case $status in
	CUT) n_cut=$((n_cut + 1)) ;;
	CLEAN) n_clean=$((n_clean + 1)) ;;
	DIRECT) break ;;
	*)
		n_fail=$((n_fail + 1)) failed=1
		[ "$KEEP" = 1 ] || break
		;;
	esac
	if [ -n "$verified" ]; then
		prev_verified=$verified prev_commits=$commits
	else
		prev_verified=-1 prev_commits=0
	fi
done

echo
echo "==== summary ($ODIR)"
echo "boots run:      $(($(wc -l <"$SUM") - 1))"
echo "VERIFY PASS:    $n_pass"
echo "power cuts:     $n_cut"
echo "clean ends:     $n_clean"
echo "failures:       $n_fail"
last=$(ls "$ODIR"/boot-*.log 2>/dev/null | tail -n 1)
if [ -n "$last" ]; then
	grep -a -E '^(SIMMLC|MLCGUARD)-STATS ' "$last" | tail -n 40 || true
fi
exit $failed
