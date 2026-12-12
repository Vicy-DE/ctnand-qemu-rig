#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Power-cut campaign: N consecutive QEMU boots on one persistent simulated NAND.
# Each boot verifies the data committed by earlier boots, then runs a workload
# until simmlc injects a power cut (emergency_restart -> QEMU exits, -no-reboot).
#
# Usage: ./run-campaign.sh [options] [-- extra kernel args]
#   -n BOOTS    number of boots (default 20)
#   -m MODE     guard (default) | passthrough | slcemu | slcpart | direct
#   -p PAIRING  simmlc pairing model: eo (default, the H27UCG8T2ATR-BC as
#               measured) | dist3 (the old single-page model)
#   -u UNIT     mlcguard unit_pages (default: the one matching the model,
#               2 for eo, 1 for dist3)
#   -N          no power cuts: every boot verifies, runs a short workload,
#               unmounts and powers off (regression run, status CLEAN)
#   -E END      like -N, but every boot ends with an orderly kernel restart
#               (reboot), power-off (poweroff) or the two in turn (mixed),
#               with UBIFS mounted and mlcguard's backup log open: the kernel
#               runs its reboot notifiers and simmlc shuts the chip down as a
#               raw NAND does. A boot that does not come down is a HANG; the
#               boot after an orderly end must attach clean (no promoted
#               backup). Status REBOOT or POWEROFF
#   -s SEED     base seed (default 1); boot i uses SEED*1000+i
#   -c CUTMAX   cut at a random op within the next CUTMAX program/erase ops (default 1500)
#   -b BLOCKS   simmlc blocks (default 128 = 256 MiB)
#   -t SECS     per-boot timeout (default 600)
#   -o DIR      output dir (default runs/<mode>-<timestamp>)
#   -r          reuse DIR/disk.img if it exists (continue a campaign)
#   -k          keep going after failures (default: stop at the first one)
#   -x          control run: a VERIFY-FAIL is the expected outcome. Exit 0 if
#               one occurred, 1 if every boot passed (the harness has no teeth)
#               or if the campaign broke in any other way
#   -D          dry run: check inputs, create the disk, print the first QEMU command
#   -h          this help
# Extra kernel args are the rig.* options listed at the top of initramfs/init.
#
# Output in DIR: disk.img (the simulated NAND), boot-NNN.log, summary.tsv.
# A boot is a failure if its log shows a simmlc rule violation, a VERIFY FAIL,
# a setup failure, a timeout, a kernel panic or no rig marker at all, if the
# manifest lost records that the previous boot reported as committed, if it
# hangs in an orderly reboot or power-off (HANG), or if mlcguard reports an
# unclean shutdown after an orderly end of the previous boot (UNCLEAN-ATTACH).
# Exit: 0 all boots passed, 1 failure found, 2 setup problem (e.g. QEMU missing).
set -euo pipefail
. "$(dirname "$0")/config.sh"

BOOTS=20 MODE=guard SEED=1 CUTMAX=1500 BLOCKS=128 TMO=600 ODIR= REUSE=0 KEEP=0 DRY=0 EXPECT_FAIL=0
PAIRING=eo UNIT= NOCUT=0 END=
while getopts "n:m:p:u:NE:s:c:b:t:o:rkxDh-:" o; do
	case $o in
	n) BOOTS=$OPTARG ;;
	m) MODE=$OPTARG ;;
	p) PAIRING=$OPTARG ;;
	u) UNIT=$OPTARG ;;
	N) NOCUT=1 ;;
	E) END=$OPTARG NOCUT=1 ;;
	s) SEED=$OPTARG ;;
	c) CUTMAX=$OPTARG ;;
	b) BLOCKS=$OPTARG ;;
	t) TMO=$OPTARG ;;
	o) ODIR=$OPTARG ;;
	r) REUSE=1 ;;
	k) KEEP=1 ;;
	x) EXPECT_FAIL=1 ;;
	D) DRY=1 ;;
	h) usage; exit 0 ;;
	-) [ "$OPTARG" = help ] && { usage; exit 0; }; usage >&2; exit 2 ;;
	*) usage >&2; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
EXTRA="$*"

for v in BOOTS SEED CUTMAX BLOCKS TMO; do
	is_uint "${!v}" || { echo "ERROR: $v must be a number, got '${!v}'" >&2; exit 2; }
done
[ "$BOOTS" -ge 1 ] || { echo "ERROR: -n needs at least 1 boot" >&2; exit 2; }
case $MODE in
guard | passthrough | direct | slcemu | slcpart) ;;
*) echo "ERROR: unknown mode '$MODE'" >&2; exit 2 ;;
esac
case $END in
'' | reboot | poweroff | mixed) ;;
*) echo "ERROR: unknown end '$END' (reboot, poweroff or mixed)" >&2; exit 2 ;;
esac
case $PAIRING in
eo | dist3) ;;
*) echo "ERROR: unknown pairing '$PAIRING' (eo or dist3)" >&2; exit 2 ;;
esac
if [ -z "$UNIT" ]; then
	case $PAIRING in dist3) UNIT=1 ;; *) UNIT=2 ;; esac
fi
is_uint "$UNIT" || { echo "ERROR: -u must be a number, got '$UNIT'" >&2; exit 2; }

need_images || exit 2
[ "$DRY" = 1 ] || need_qemu || exit 2
ODIR=${ODIR:-$RUNS/$MODE-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$ODIR"
DISK=$ODIR/disk.img
SUM=$ODIR/summary.tsv
if [ "$REUSE" = 1 ] && [ -f "$DISK" ]; then
	echo "reusing $DISK"
else
	make_disk "$DISK" "$BLOCKS"
	printf 'boot\tstatus\tverify\tcommits\tcut_op\tcut_damage\tguard_patches\tsim_reads\tsecs\tnote\n' >"$SUM"
fi

end_for() { # boot index -> rig.end value, empty for none
	case $END in
	mixed) if [ $(($1 % 2)) -eq 1 ]; then echo reboot; else echo poweroff; fi ;;
	*) echo "$END" ;;
	esac
}

append_for() { # boot index
	local e
	e=$(end_for "$1")
	echo "$BASE_APPEND rig.mode=$MODE rig.pairing=$PAIRING rig.unit=$UNIT rig.seed=$((SEED * 1000 + $1)) rig.boot=$1 rig.cutmax=$CUTMAX rig.blocks=$BLOCKS$([ "$NOCUT" = 1 ] && echo " rig.nocut=1")${e:+ rig.end=$e}${EXTRA:+ $EXTRA}"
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

echo "campaign: $BOOTS boots, mode=$MODE pairing=$PAIRING unit_pages=$UNIT$([ "$NOCUT" = 1 ] && echo " NO CUTS")${END:+ end=$END} seed=$SEED cutmax=$CUTMAX blocks=$BLOCKS -> $ODIR"
cat "$OUT/logs/mlcguard-origin.txt" 2>/dev/null || true
prev_verified=-1 prev_commits=0 failed=0 prev_orderly=0
n_pass=0 n_cut=0 n_clean=0 n_fail=0 n_verify_fail=0 n_orderly=0 n_clean_rec=0
t_start=$(date +%s)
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
	# simmlc read effects (eo) up to the verification: open/partner/weak
	simrd=$(awk '/^SIMMLC-STATS open_reads /{o=$3} /^SIMMLC-STATS partner_reads /{p=$3} /^SIMMLC-STATS weak_reads /{print o "/" p "/" $3; exit}' "$log")
	grep -aq 'RIG: VOLREAD ERROR' "$log" && note="volume read error (see log)"
	# orderly end (-E): how it ended, and whether the reboot notifier of
	# mlcguard programmed something (its CLEAN record) before the chip
	# was shut down
	orderly=$(sed -n 's/.*RIG: BOOT ORDERLY-END \([a-z]*\) .*/\1/p' "$log" | tail -n 1)
	end_progs=$(sed -n 's/.*RIG: BOOT ORDERLY-END [a-z]* programs=\([0-9]*\).*/\1/p' "$log" | tail -n 1)
	down_progs=$(sed -n 's/.*SIMMLC SHUTDOWN: .*(\([0-9]*\) programs.*/\1/p' "$log" | tail -n 1)

	if grep -aq 'SIMMLC RULE VIOLATION' "$log"; then
		status=VIOLATION note=$(grep -a 'SIMMLC RULE VIOLATION' "$log" | head -n 1 | sed 's/.*VIOLATION: //')
	elif grep -aq 'RIG: VERIFY FAIL' "$log"; then
		status=VERIFY-FAIL note=$(sed -n 's/.*RIG: VERIFY FAIL //p' "$log" | head -n 1)
	elif grep -aq 'RIG: SETUP FAIL' "$log"; then
		status=SETUP-FAIL note=$(sed -n 's/.*RIG: SETUP FAIL //p' "$log" | head -n 1)
	elif grep -aq 'RIG: DIRECT RESULT' "$log"; then
		status=DIRECT note=$(sed -n 's/.*RIG: DIRECT RESULT: //p' "$log" | head -n 1)
	elif [ -n "$orderly" ] && { [ $rc -eq 124 ] || [ $rc -eq 137 ]; }; then
		status=HANG note="$orderly did not complete within ${TMO}s"
		late=$(sed -n 's/.*SIMMLC OPERATION AFTER SHUTDOWN: \([^;]*\).*/\1/p' "$log" | head -n 1)
		[ -n "$late" ] && note="$note: $late after the chip was shut down"
	elif [ $rc -eq 124 ] || [ $rc -eq 137 ]; then
		status=TIMEOUT note="no exit within ${TMO}s"
	elif grep -aq 'Kernel panic' "$log"; then
		status=PANIC note=$(grep -a 'Kernel panic' "$log" | head -n 1)
	elif [ -n "$cut_op" ]; then
		status=CUT
	elif [ -n "$orderly" ]; then
		if [ "$orderly" = reboot ]; then status=REBOOT; else status=POWEROFF; fi
		if [ -z "$down_progs" ]; then
			note="simmlc did not shut the chip down (shutdown=0?): says nothing about the reboot order"
		elif [ -n "$end_progs" ]; then
			if [ "$down_progs" -gt "$end_progs" ]; then
				note="clean record written at $orderly ($((down_progs - end_progs)) page programs)"
				n_clean_rec=$((n_clean_rec + 1))
			else
				note="nothing programmed at $orderly"
			fi
		fi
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
	# After an orderly end (unmount, reboot or power-off) mlcguard must find
	# its log closed: a promoted backup means the CLEAN record is missing.
	if [ "$prev_orderly" = 1 ] && grep -aq 'mlcguard: unclean shutdown' "$log"; then
		case $status in
		CUT | CLEAN | REBOOT | POWEROFF)
			status=UNCLEAN-ATTACH note="mlcguard promoted a backup although the previous boot ended in order"
			;;
		esac
	fi
	[ -n "$verified" ] && n_pass=$((n_pass + 1))

	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$status" "${verified:--}" "$commits" "${cut_op:--}" "${cut_damage:--}" "${patches:--}" "${simrd:--}" "$secs" "$note" >>"$SUM"
	printf 'boot %3d  %-11s verify=%-5s commits=%-4s cut_op=%-5s patches=%-5s %3ss  %s\n' "$i" "$status" "${verified:--}" "$commits" "${cut_op:--}" "${patches:--}" "$secs" "${note:-$cut_damage}"

	case $status in
	CUT) n_cut=$((n_cut + 1)) ;;
	CLEAN) n_clean=$((n_clean + 1)) ;;
	REBOOT | POWEROFF) n_orderly=$((n_orderly + 1)) ;;
	DIRECT) break ;;
	*)
		n_fail=$((n_fail + 1)) failed=1
		[ "$status" = VERIFY-FAIL ] && n_verify_fail=$((n_verify_fail + 1))
		[ "$KEEP" = 1 ] || break
		;;
	esac
	case $status in CLEAN | REBOOT | POWEROFF) prev_orderly=1 ;; *) prev_orderly=0 ;; esac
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
if [ -n "$END" ]; then
	echo "orderly reboots/power-offs: $n_orderly (clean record written at $n_clean_rec of them)"
fi
echo "failures:       $n_fail"
echo "wall time:      $(($(date +%s) - t_start)) s"
grep -a -E '^(SIMMLC|MLCGUARD)-STATS ' "$log" | tail -n 40 || true

if [ -n "$END" ] && [ "$failed" = 0 ] && [ "$MODE" = guard ] && [ "$n_clean_rec" -eq 0 ]; then
	echo "no boot had anything to mark clean at its reboot: the run proves nothing" >&2
	exit 1
fi
if [ "$EXPECT_FAIL" = 1 ]; then
	if [ "$n_verify_fail" -gt 0 ]; then
		echo "control: VERIFY-FAIL occurred, as expected for this mode"
		exit 0
	fi
	echo "control: NO verify failure - the unprotected control should have failed" >&2
	exit 1
fi
exit $failed
