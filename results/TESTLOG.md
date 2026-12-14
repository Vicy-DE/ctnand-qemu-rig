# Test log of the cleanup pass (2026-12-11)

One line per test run, in order. Campaign tables are in [RESULTS.md](RESULTS.md).

| Test | Command | Result |
|---|---|---|
| Module build, W=1 | `make` | `simmlc.ko`, `mlcguard.ko` (pinned `dc3a7ab`): 0 warnings, modcheck `RESULT: OK` |
| Boot time | `tools/bench-boot.sh -r 5 runs/guard-200-v2/disk.img` | median 8.85 s before, 7.30 s after, see [boot-time.md](boot-time.md) |
| Smoke campaign | `make campaign N=3 SEED=3` | 3 boots, 3 VERIFY PASS, 3 cuts (1 upper page), 25 s |
| Snapshot fallback | `fetch-debs.sh` with the live mirror URLs broken (2 packages) | both fetched from snapshot.debian.org, sha256 ok |
| Guard regression | `./run-campaign.sh -n 60 -s 21 -o runs/guard-60-v3` | 60 boots, 60 VERIFY PASS, 60 cuts (23 upper page, 37 lower page), 0 violations, 558 s |
| Passthrough control | `./run-campaign.sh -n 20 -s 21 -m passthrough -x -o runs/passthrough-20-v3` | VERIFY-FAIL at boot 5 after an upper-page cut at boot 4 (expected); per-boot results identical to passthrough-20 |
| slc-mode partition finding | `make campaign MODE=slcpart N=5 SEED=2` | reproduced: VERIFY-FAIL at boot 2 after one lower-page cut (`WARNING ... mtdcore.c:1533`, UBI `-74`, UBIFS `-5`, mount fails) |
| Raw MLC | `make campaign MODE=direct N=1` | `ubiattach refused the raw MLC device (expected)` |
| Ideal-SLC baseline | `make baseline N=10 SEED=4` | 10 boots, 10 VERIFY PASS, 10 cuts, 104 s |
| Fresh clone | `git clone`, `make` (8 min 21 s, download-bound), `make campaign N=20 SEED=11`, `make control N=20 SEED=5` | build: 0 warnings, modcheck OK; campaign: 20 boots, 20 VERIFY PASS, per-boot results identical to the first 20 boots of guard-200-v2; control: VERIFY-FAIL at boot 2 (expected) |
| Source selection and final build | fresh clone at HEAD: `fetch-mlcguard.sh` with a sibling `../mlcguard`, with `MLCGUARD_SRC`, and pinned; `make build`; `make check`; `make campaign N=3 SEED=3` | all three sources resolve, same source checksum; 0 warnings, modcheck OK; 3 boots, 3 VERIFY PASS, identical to the first smoke campaign |

# Test log of the pairing update (2026-12-12)

`simmlc` gets the pairing of the SK Hynix H27UCG8T2ATR-BC as measured on the
board (`pairing=eo`, the new default); the old single-page model stays
available as `pairing=dist3`. `mlcguard` pinned at `7e6d7d4` (write units,
`unit_pages=2`).

| Test | Command | Result |
|---|---|---|
| Module build, W=1 | `make` | `simmlc.ko`, `mlcguard.ko` (sibling checkout `7e6d7d4`): 0 warnings, modcheck `RESULT: OK`; checkpatch on `simmlc.c`: 0 errors, 0 warnings |
| Static checks | `make check` | `bash -n`, `sh -n`, `py_compile` ok (shellcheck not installed) |
| Pairing self-test | every `simmlc` load | the unit rule, the MTD pairing scheme and the measured page table (written out page by page) agree for both models, else the load fails |
| Old model unchanged | `./run-campaign.sh -n 3 -s 3 -p dist3` | 3 boots, 3 VERIFY PASS; cut positions, damaged pages and commit counts identical to the smoke campaign of the cleanup pass (`make campaign N=3 SEED=3`, before this change) |
| Smoke, new model | `./run-campaign.sh -n 3 -s 3` | 3 boots, 3 VERIFY PASS, 3 lower-couple cuts (each also damaging the first half of its word line) |
| Ideal SLC on the new model | `./run-campaign.sh -n 3 -s 4 -m slcemu` | 3 boots, 3 VERIFY PASS (lower pages of the `eo` model, page 98 instead of 99 in boot 1) |
| Kernel slc-mode on the new model | `./run-campaign.sh -n 5 -s 2 -m slcpart -x` | VERIFY-FAIL at boot 2 after one lower-page cut, as on the old model (expected) |
| `unit_pages=1` on the new model, no cuts | `./run-campaign.sh -n 5 -s 1 -u 1 -N -k` | boot 1 CLEAN, boots 2-5 VERIFY-FAIL `ubiattach failed`: UBI's volume table (LEB 0 of the layout volume: 24576 bytes = pages 2, 3, 4 of the PEB) ends on page 4, the first page of an open upper couple: `error -74 (ECC error)` on both copies, "both volume tables are corrupted"; `sim_reads` 8/2/0. The board's failure, without any power cut |
| Cuts aimed at upper pages | `./run-campaign.sh -n 4 -s 5 -- rig.cutkind=2` | 4 boots, 4 VERIFY PASS, 4 upper-couple cuts: each destroyed the partner lower couple (198-199, 54-55, 50-51, 22-23), two of them also the first half of their word line; 1 weak read (`sim_reads` 0/0/1 in boot 4) |
| Control: `unit_pages=1` on `eo` | `./run-campaign.sh -n 30 -s 33 -u 1 -x -o runs/unit1-eo-30` | VERIFY-FAIL at boot 2 (expected): UBI volume table on an open upper couple, both copies ECC error, `ubiattach` fails; boot 1's cut hit pool page 193 (upper in `eo`) and destroyed pool records 186-187 |
| Control: passthrough on `eo` | `./run-campaign.sh -n 30 -s 21 -m passthrough -x -o runs/passthrough-eo-30` | VERIFY-FAIL at boot 3 (expected), after the first upper-couple cut (boot 2: block 62 page 116, partner couple 110-111 destroyed): UBI ECC error, UBIFS `corruption -3`, "LEB 14 scanning failed", mount fails |
| Control: `unit_pages=1` on `eo`, no cuts | `./run-campaign.sh -n 10 -s 1 -u 1 -N -x -o runs/unit1-eo-nocut-10` | boot 1 CLEAN (64 commits, clean unmount), boot 2 VERIFY-FAIL `ubiattach failed` (expected): the volume table on an open upper couple; `sim_reads` 8/2/0 |
| Control: kernel slc-mode on `eo` | `./run-campaign.sh -n 5 -s 2 -m slcpart -x -o runs/slcpart-eo-5` | VERIFY-FAIL at boot 2 after one lower-page cut (expected, as on `dist3`): `WARNING ... mtdcore.c:1533`, UBI `-74`, UBIFS `-5`, mount fails |
| Ideal-SLC baseline on `eo` | `./run-campaign.sh -n 20 -s 4 -m slcemu -o runs/slcemu-eo-20` | 20 boots, 20 VERIFY PASS, 20 cuts (19 page programs, 1 erase), 0 violations, 800 s |
| Comparison: `unit_pages=1` on `dist3` | `./run-campaign.sh -n 20 -s 33 -p dist3 -u 1 -o runs/unit1-dist3-20` | 20 boots, 20 VERIFY PASS (1 upper-page, 18 lower-page, 1 erase cut), 854 s: the old model passes the configuration that failed on the board |
| No-cut regression, `mlcguard` `unit_pages=2` on `eo` | `./run-campaign.sh -n 30 -s 32 -N -o runs/nocut-eo-30` | 30 boots, 30 CLEAN, 30 VERIFY PASS (1856 records at the last boot), 0 violations, 1553 s; 34 weak reads, each reported once and scrubbed by UBI (`open_euclean` 0: all on blocks not written since the attach) |
| Guard, cuts aimed at upper pages | `./run-campaign.sh -n 50 -s 41 -o runs/guard-eo-upper-50 -- rig.cutkind=2` | 50 boots, 50 VERIFY PASS, 50 upper-couple cuts (24 first page, 26 second page), every partner lower couple destroyed and served from the backup (1 patch at the start of each of boots 2-50), 0 violations, 2277 s; 66 weak reads, 4 withheld by `mlcguard` (`open_euclean`), 62 UBI scrubs |
| Last cut of guard-eo-upper-50 verified | copy of its `disk.img`, `./run-campaign.sh -r -n 1 -s 4199 -N -o runs/guard-eo-upper-50-final` | VERIFY PASS 2963 (= 2859 verified + 104 committed by boot 50), 1 patch, CLEAN |
| **Guard campaign, `mlcguard` 7e6d7d4 `unit_pages=2` on `eo`** | `./run-campaign.sh -n 200 -s 31 -o runs/guard-eo-200` | **200 boots, 200 VERIFY PASS, 200 cuts (66 upper couple, 133 lower couple, 1 erase; 71 in the pool), 0 violations**, 3668 records at the last boot, 5156 s |
| Last cut of guard-eo-200 verified | copy of its `disk.img`, `./run-campaign.sh -r -n 1 -s 3199 -N -o runs/guard-eo-200-final` | VERIFY PASS 3669 (= 3668 + 1), 1 patch, CLEAN |
| `simmlc` with a `_reboot` hook, `mlcguard` 7e6d7d4 | `MLCGUARD_SRC=<checkout at 7e6d7d4> make build`; `./run-campaign.sh -n 3 -s 51 -E reboot -t 300 -o runs/reboot-old-7e6d7d4` | modules 0 warnings, modcheck OK; boot 1 **HANG** (expected): `program by reboot` after the chip was shut down, hung-task report with the stack of the board |
| Control: fixed `mlcguard`, notifier below the MTD core's | `./build-modules.sh -w W=1 KCFLAGS=-DMLCG_REBOOT_PRIORITY=-1`; `./run-campaign.sh -n 2 -s 51 -E reboot -t 180 -o runs/reboot-wrong-order` | boot 1 REBOOT after the 10 s timeout (nothing programmed), boot 2 UNCLEAN-ATTACH, 1 patch (expected) |
| Control: `mlcguard` 7e6d7d4, `simmlc` without the hook | `./run-campaign.sh -n 3 -s 51 -E reboot -t 180 -o runs/reboot-old-noshutdown -- rig.simargs=shutdown=0` | 3 reboots complete (12-13 s), campaign rejected as vacuous (exit 1, expected) |
| **Reboot campaign, `mlcguard` 621e2a8** | `make build` (sibling checkout at 621e2a8, 0 warnings, modcheck OK); `./run-campaign.sh -n 30 -s 52 -E mixed -t 180 -o runs/reboot-eo-30` | **30 boots: 15 REBOOT, 15 POWEROFF, none hangs, CLEAN record written at 30 of 30, 30 VERIFY PASS**, 0 violations, 426 s |
| No-cut regression, 621e2a8 | `./run-campaign.sh -n 5 -s 53 -N -o runs/nocut-eo-5-fix` | 5 CLEAN, 5 VERIFY PASS, 69 s |
| Cut regression, 621e2a8 | `./run-campaign.sh -n 30 -s 54 -o runs/guard-eo-30-fix` | 30 boots, 30 VERIFY PASS, 30 cuts (8 upper couple, 22 lower couple), 0 violations, 242 s |
| Static checks | `make check`; `checkpatch.pl --no-tree -f simmlc/simmlc.c` | `bash -n`, `sh -n`, `py_compile` ok; checkpatch 0 errors, 0 warnings |

# Test log of the `mlcguard` 0.2 pin (2026-12-14)

`MLCGUARD_COMMIT` in `config.sh`: 621e2a8 -> 7d42402 (0.2, `lock_units`).

| Test | Command | Result |
|---|---|---|
| Module build from the pin | `fetch-mlcguard.sh`'s steps into `dl/mlcguard-7d42402...` (fetch by commit id from GitHub, id verified); `MLCGUARD_SRC=<that directory> make build` | `simmlc.ko`, `mlcguard.ko`: 0 warnings, modcheck `RESULT: OK`; `modinfo`: version 0.2, parameter `lock_units` (default 4); sources identical to the sibling checkout at 7d42402 |
| **Guard campaign, `mlcguard` 7d42402 `unit_pages=2` on `eo`** | `./run-campaign.sh -n 30 -s 71 -o runs/guard-eo-30-7d42402` | **30 boots, 30 VERIFY PASS, 30 cuts (11 upper couple, 19 lower couple), 0 violations**, `lock_units 4` in every boot, 522 records verified at boot 30, 245 s |
| Last cut of guard-eo-30-7d42402 verified | copy of its `disk.img`, `./run-campaign.sh -r -n 1 -s 7199 -N -o runs/guard-eo-30-7d42402-final` | VERIFY PASS 545 (= 522 + 23), 1 patch, CLEAN |
