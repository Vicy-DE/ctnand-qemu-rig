# Power-cut campaign results

Each boot runs Debian 13's armmp kernel (6.12.121+deb13) in QEMU. It loads `simmlc`
(simulated MLC NAND, persistent across boots) and `mlcguard`, attaches UBI, mounts
UBIFS and verifies every file that earlier boots fsync'ed (sha256 manifest). It
then writes until `simmlc` injects a power cut, damaging pages as MLC does: an
interrupted upper-page program destroys its paired lower page. The next boot
verifies again.

Two pairing models (README, "The damage model and its limits"):

- **`eo`**, since 2026-12-12 the default: the SK Hynix H27UCG8T2ATR-BC of the
  Cubietruck as measured on the board. Pages come in couples (2j, 2j+1); an
  interrupted program of an upper couple destroys both pages of its partner
  lower couple; the first page of an upper couple is unreadable until the second
  is programmed.
- **`dist3`**: the single-page distance-3 model the rig had before. It is wrong
  for this chip; the campaigns of 2026-12-10/11 below ran on it.

## Pairing model `eo` (the chip as measured), `mlcguard` 7e6d7d4 (2026-12-12)

`unit_pages` is `mlcguard`'s write unit: 2 = one couple per page of the guard
device (16384 bytes), the setting for this chip; 1 = single pages, the setting
of the board's first installation. "Expected" is what the campaign must show:
PASS = every boot verifies, FAIL = a verify failure must occur (control).

In short: with `unit_pages=2`, `mlcguard` 7e6d7d4 came through 250 boots with a
power cut (116 cuts on an upper couple, each destroying a lower couple written
earlier) and 30 boots without, with no lost file; the last cut of both cut
campaigns was verified by one extra boot. Every control failed as it must:
without backups (passthrough) at the boot after the first upper-couple cut;
with single-page units at the first boot after the format, without any cut,
as on the board; the kernel's slc-mode partitions after one cut. The ideal-SLC
baseline passed.

| Campaign | Mode | `unit_pages` | Boots | Upper-couple cuts | Lower-couple cuts | Erase cuts | Verify failures | Files verified at last boot | Expected | Outcome |
|---|---|---|---|---|---|---|---|---|---|---|
| **guard-eo-200 (seed 31)** | guard | 2 | **200** | **66** | **133** | **1** | **0** | **3668** | PASS | as expected |
| **guard-eo-upper-50 (cuts aimed at upper pages, seed 41)** | guard | 2 | **50** | **50** | 0 | 0 | **0** | **2859** | PASS | as expected |
| **nocut-eo-30 (no cuts, regression, seed 32)** | guard | 2 | **30** | - | - | - | **0** | **1856** | PASS | as expected |
| unit1-eo-nocut-10 (no cuts, seed 1) | guard | 1 | 2 | - | - | - | **1** (boot 2) | - | FAIL | as expected |
| unit1-eo-30 (seed 33) | guard | 1 | 2 | 1 | 0 | 0 | **1** (boot 2) | - | FAIL | as expected |
| slcpart-eo-5 (kernel slc-mode partition, seed 2) | slcpart | - | 2 | 0 | 1 | 0 | **1** (boot 2) | - | FAIL | as expected |
| slcemu-eo-20 (ideal SLC baseline, seed 4) | slcemu | - | 20 | 0 | 19 | 1 | 0 | 780 | PASS | as expected |
| passthrough-eo-30 (seed 21) | passthrough | 2 | 3 | 1 | 1 | 0 | **1** (boot 3) | - | FAIL | as expected |

- **guard-eo-200:** the main campaign: `mlcguard` 7e6d7d4 with `unit_pages=2` on the
  measured pairing, cuts at random program or erase operations. 200 consecutive
  boots on one simulated flash, 200 cuts: 66 on an upper couple (32 on its first
  page, 34 on its second), each destroying both pages of the partner lower couple;
  133 on a lower couple (71 of them on a second page, which also destroyed the
  first); 1 erase. 71 cuts landed in the backup pool. 0 verify failures, 0
  programming-order violations, 3668 commit records at the last boot. The cut of
  boot 200 was verified by one more boot without a cut on a copy of the flash
  (guard-eo-200-final: VERIFY PASS 3669 = 3668 + 1). 197 boots started with 1 patch;
  the other 3 followed no cut (boot 1) or a cut on the first record of a new pool
  block (boots 43, 70), which leaves nothing to patch. `simmlc` gave 290 weak reads
  up to the verifications; `mlcguard` withheld 17 (`open_euclean`), over the whole
  campaign (workload included) UBI logged 457 fixable bit-flips and scrubbed 358
  blocks. Runtime 5156 s (25.8 s per boot on a host
  shared with other heavy jobs; 9-10 s per boot when idle).
- **guard-eo-upper-50:** `rig.cutkind=2`: the countdown runs over upper-page programs
  only, so every cut lands on an upper couple. 50 boots, 50 upper-couple cuts (24 on
  the first page of the couple, 26 on the second, which also destroyed the first
  half of the word line), each destroying both pages of the partner lower couple:
  0 verify failures, 0 programming-order violations, 2859 commit records at the
  last boot, runtime 2277 s. `mlcguard` served the lost couple from its backup
  after each cut: boots 2-50 each start with 1 patch (boot 1 had no cut before it).
  The cut of boot 50 was verified by one more boot without a cut on a copy of the
  flash (guard-eo-upper-50-final: `-r -N -n 1`): VERIFY PASS 2963 = 2859 + 104
  commits, 1 patch. No cut landed in the pool: with `unit_pages=2` the
  pool programs lower couples only. `simmlc` gave 66 weak reads up to the
  verifications; `mlcguard` withheld 4 of them (`open_euclean`: newest upper couple
  of a block it had written since the attach), UBI scrubbed 62 blocks.
- **passthrough-eo-30:** `mlcguard passthrough=1` (no backups) on the measured
  pairing: the first upper-couple cut (boot 2, block 62 page 116) destroyed the
  partner lower couple 110-111, written and fsync'ed earlier; at boot 3 UBI reads
  `error -74 (ECC error)` in PEB 46, UBIFS finds "corruption -3" in the journal
  (LEB 14), "LEB 14 scanning failed", and the root does not mount.
- **nocut-eo-30:** the no-cut regression of `mlcguard` 7e6d7d4 with `unit_pages=2`:
  30 boots, each verifying, writing 64 files, unmounting and powering off; 30 CLEAN,
  0 verify failures, 0 programming-order violations, 0 patches, runtime 1553 s.
  `simmlc` returned 34 weak reads (the first page of a block's newest upper couple
  with bitflips at the threshold), 33 of them while UBI attached and UBIFS mounted.
  All 34 were on blocks `mlcguard` had not written since its attach, so they were
  reported (`open_euclean` 0) and UBI scrubbed each block once (34 "fixable
  bit-flip", 34 "scrubbed PEB"): no scrub loop, no loss.
- **unit1-eo-nocut-10:** the board's failure without any power cut. Boot 1
  formats, writes 64 files, unmounts and powers off cleanly; boot 2 cannot attach
  UBI: the volume table ends on the first page of an open upper couple (8 reads of
  open couples, 2 partner reads with bitflips up to the verification). With the
  dist3 model the same configuration passes (dist3 campaigns below).
- **unit1-eo-30:** `mlcguard` with single-page units on the measured chip fails at
  the first boot after the format, whatever the cut did: UBI's volume table
  (24576 bytes = pages 2, 3, 4 of its PEB) ends on page 4, the first page of an
  upper couple whose second page is never written. Both copies read
  `error -74 (ECC error)`, "both volume tables are corrupted", `ubiattach` fails.
  The cut of boot 1 had landed on page 193 of pool block 2: with single pages the
  pool programs pages 1, 3, 5, ... as "lower" pages, but 193 is the second page of
  the upper couple 192-193, and the cut destroyed the pool records in 186-187.
  This is the board's failure (data lost without any power cut, pool programming
  upper pages).

- **slcpart-eo-5:** the kernel's `slc-mode` emulation (`MTD_SLC_ON_MLC_EMULATION`)
  applies to the measured chip as well: `simmlc` registers the `eo` pairing with
  the MTD core, and the emulation uses its lower pages (0, 1, 2, 3, 6, 7, ...).
  It fails as on the old model: after one cut on a lower-page program (block 44
  page 10) the next mount hits `WARNING ... mtdcore.c:1533` (short read on the
  uncorrectable page), UBI `-74`, UBIFS `-5`, the root does not mount.
- **slcemu-eo-20:** the rig's own baseline on the new model: `simmlc` exports only
  the lower pages of the `eo` pairing as an ideal SLC device (a cut damages only
  the target page), no `mlcguard`. 20 boots, 20 cuts (19 page programs, 1 erase),
  every boot verified, 0 programming-order violations. Runtime 800 s on a host
  under heavy load.
## Orderly reboots: `mlcguard` 621e2a8 against 7e6d7d4 (2026-12-12)

On the board every `systemctl reboot` of the system running from the NAND hung:
`mlcguard` 7e6d7d4 wrote its CLEAN record from the MTD `_reboot` hook, which the
MTD core calls after the hook of the lower raw NAND (`nand_shutdown()`), and
blocked in `nand_get_device()` for ever. The rig had not seen it: `simmlc` had no
`_reboot` hook, and the boots without a cut unmount before they power off, which
leaves nothing to write at the reboot. Since this day `simmlc` shuts the chip down
at reboot as the raw NAND layer does, and `run-campaign.sh -E` ends each boot by
`reboot(2)` with UBIFS mounted and the backup log open (README, "Orderly reboots").

| Campaign | `mlcguard` | `simmlc` | Boots | Outcome | Expected |
|---|---|---|---|---|---|
| reboot-old-7e6d7d4 (seed 51, reboot) | 7e6d7d4 | shuts down | 1 | **HANG** at boot 1: `program by reboot` after the shutdown, QEMU killed after 300 s | HANG, as on the board |
| reboot-old-noshutdown (seed 51, reboot) | 7e6d7d4 | `shutdown=0` (as before) | 3 | 3 reboots complete, campaign rejected as vacuous | no hang: why the rig missed it |
| reboot-wrong-order (seed 51, reboot) | 621e2a8 built with `-DMLCG_REBOOT_PRIORITY=-1` | shuts down | 2 | boot 1 reboots after the notifier's 10 s timeout, boot 2 **UNCLEAN-ATTACH** (1 patch) | no hang, but the CLEAN record is lost and the harness says so |
| **reboot-eo-30 (seed 52, reboot and power-off in turn)** | **621e2a8** | shuts down | **30** | **30 come down (15 reboots, 15 power-offs), CLEAN record written at all 30, every next attach clean, 30 VERIFY PASS** | PASS |
| nocut-eo-5-fix (seed 53, no cuts) | 621e2a8 | shuts down | 5 | 5 CLEAN, 5 VERIFY PASS | PASS |
| guard-eo-30-fix (seed 54, power cuts) | 621e2a8 | shuts down | 30 | 30 VERIFY PASS, 30 cuts (8 upper couple, 22 lower couple), 29 boots with 1 patch | PASS |

- **reboot-old-7e6d7d4:** the reproduction. `simmlc` logs `SIMMLC SHUTDOWN` (the
  MTD core's notifier for the lower device), then `SIMMLC OPERATION AFTER SHUTDOWN:
  program by reboot` with the stack `mlcg_reboot` <- `mtd_reboot_notifier` <-
  `kernel_restart`, and later the kernel's hung-task report ("blocked for more than 120 seconds") for the same
  task: the stack of the board's UART log, with `sm_get_device` in the place of
  `nand_get_device`. Console excerpt:
  [reboot-old-7e6d7d4.hang.txt](reboot-old-7e6d7d4.hang.txt).
- **reboot-old-noshutdown:** the same module on `simmlc` without the hook reboots
  in 12 s every time. The harness marks such boots ("simmlc did not shut the chip
  down") and fails the campaign, because it says nothing about the order.
- **reboot-wrong-order:** `mlcguard` 621e2a8 has a second line of defence: its
  notifier runs the marking in a work item and waits at most 10 s. Built with the
  notifier below the MTD core's (the order that hung), the work item blocks in
  `simmlc`, the notifier logs "backup log not marked clean within 10 s" and the
  reboot completes. The next attach promotes the newest backup, as after a power
  cut, and the harness reports `UNCLEAN-ATTACH`: a lost CLEAN record does not
  pass unnoticed either.
- **reboot-eo-30:** the fix. At every reboot and power-off `mlcguard` programmed
  one write unit (2 pages: the CLEAN record) between the last workload write and
  the shutdown of the chip, nothing arrived after the shutdown, and no boot
  promoted a backup. 1856 commit records verified at boot 30, 0 violations, 426 s.
- **nocut-eo-5-fix, guard-eo-30-fix:** regression of the changed `simmlc` and
  `mlcguard` on the existing campaigns.

## `mlcguard` 0.2 (7d42402) as the pin (2026-12-14)

`config.sh` pins `mlcguard` 7d42402 (0.2: reads and writes in pieces of at most
`lock_units` pages, default 4, the guard lock released between the pieces). The
module was built from the pinned commit as fetched from GitHub
(`MLCGUARD_SRC=dl/mlcguard-7d42402... make build`: 0 warnings, modcheck OK,
`version 0.2`, sources sha256 fa8953c29895449e); every boot logged `lock_units 4`.
The campaigns behind the 0.2 release (seeds 31, 33, 41, 43, 61, 32, 52, 21) are
summarised in mlcguard's README.

| Campaign | Mode | `unit_pages` | Boots | Upper-couple cuts | Lower-couple cuts | Erase cuts | Verify failures | Files verified at last boot | Expected | Outcome |
|---|---|---|---|---|---|---|---|---|---|---|
| **guard-eo-30-7d42402 (seed 71)** | guard | 2 | **30** | **11** | **19** | 0 | **0** | **522** | PASS | as expected |

- **guard-eo-30-7d42402:** 30 consecutive boots on one simulated flash, 30 cuts:
  11 on an upper couple, each destroying both pages of the partner lower couple
  (3 also the first half of their own word line), 19 on a lower couple (12 of
  them on a second page, taking the first with it). 30 VERIFY PASS, 0
  programming-order violations; boots 2-30 started with 1 patch. The cut of boot
  30 was verified by one more boot without a cut on a copy of the flash
  (guard-eo-30-7d42402-final: VERIFY PASS 545 = 522 + 23, 1 patch, CLEAN).
  Runtime 245 s.

## Pairing model `dist3` (old, single pages): 2026-12-10/11, and one comparison of 2026-12-12

| Campaign | Boots | Upper-page cuts | Lower-page cuts | Erase cuts | Verify failures | Files verified at last boot |
|---|---|---|---|---|---|---|
| unit1-dist3-20 (2026-12-12: `mlcguard` 7e6d7d4 with `unit_pages=1`, seed 33) | 20 | 1 | 18 | 1 | 0 | 588 |
| guard-20 (`mlcguard`) | 20 | 9 | 11 | 0 | 0 | 584 |
| guard-20-final (`mlcguard`, final `/init`) | 20 | 4 | 16 | 0 | 0 | 513 |
| guard-erasecut-10 (`mlcguard`, cuts aimed at erases) | 10 | 0 | 0 | 10 | 0 | 646 |
| **guard-500 (`mlcguard`, seed 7)** | **500** | **155** | **342** | **3** | **0** | **14445** |
| **guard-200-v2 (cleaned-up `mlcguard`, seed 11)** | **200** | **67** | **132** | **1** | **0** | **5345** |
| guard-60-v3 (rig cleanup pass, pinned `mlcguard` `dc3a7ab`, seed 21) | 60 | 23 | 37 | 0 | 0 | 1681 |
| guard-20-fresh (fresh `git clone`, `make`, `make campaign N=20 SEED=11`) | 20 | 8 | 12 | 0 | 0 | 584 |
| passthrough-20 (control: protection off) | 5 | 1 | 3 | 0 | **1** | 76 |
| passthrough-20-v3 (control after the rig cleanup, seed 21) | 5 | 1 | 3 | 0 | **1** | 76 |
| slcemu-20 (ideal SLC mode, rig sanity check) | 20 | 0 | 20 | 0 | 0 | 786 |
| slcpart-3 (kernel slc-mode partitions) | 2 | 0 | 1 | 0 | **1** | 0 |
| slcpart-5-v3 (kernel slc-mode partitions, after the rig cleanup, seed 2) | 2 | 0 | 1 | 0 | **1** | 0 |

- **unit1-dist3-20 (comparison, 2026-12-12):** `mlcguard` 7e6d7d4 with single-page
  units, the configuration the board failed with, on the old model: 20 boots, 0
  verify failures. The same configuration fails at boot 2 on the measured pairing
  (unit1-eo-30, unit1-eo-nocut-10). The old model could not show the board's
  failure; the new one does.
- **guard-500:** 500 consecutive boots on one simulated flash, 0 verify failures,
  0 NAND programming-order violations. Runtime 6971 s. It ran the
  pre-cleanup `mlcguard` build.
- **guard-200-v2:** regression run after the cleanup and optimization pass of `mlcguard` (batched reads, request-buffer backups, CLEAN record). 200 boots on a fresh flash, 0 verify failures. Runtime 2612 s.
- **guard-60-v3:** regression run after the cleanup of the rig itself (scripts,
  `simmlc` comments, boot options `quiet cryptomgr.notests`). 60 boots on a fresh
  flash, 0 verify failures, 0 programming-order violations. Runtime 558 s: 9.3 s
  per boot, against 10.5 s for the first 60 boots of guard-200-v2 (boots get
  slower as the manifest grows, so only equal boot counts compare).
- **guard-20-fresh:** run from a fresh clone in an empty directory, with all
  inputs downloaded again and `mlcguard` fetched at its pinned commit. Same seed
  as guard-200-v2, and its 20 boots match the first 20 boots of that campaign
  line by line (cut position, damaged pages, commit and verify counts). Runtime
  187 s: 9.4 s per boot, against 10.3 s for the same 20 boots before.
- **passthrough-20:** without protection, the first upper-page cut made UBIFS
  unmountable at the next boot (`corruption -3`).
- **passthrough-20-v3:** the control still fails after the cleanup, and it fails
  identically: same seed as passthrough-20, same four cuts on the same pages,
  same commit counts, same `corruption -3` at boot 5. The changes to the rig did
  not change what it tests.
- **slcpart-3:** the kernel's own `slc-mode` partitions fail after one cut on 6.12:
  a short read on an uncorrectable page triggers `WARN mtdcore.c:1533`, UBI
  returns `-EIO` and UBIFS does not mount.

Damage model limits: cuts land between flash operations (damage is applied, then
the guest restarts). The pairing scheme of these campaigns (distance 3 over single
pages) was an assumption; the measurement of 2026-12-12 showed it is wrong for the
H27UCG8T2ATR-BC (see the `eo` campaigns above).

Per-boot data: `<campaign>.summary.tsv`.
