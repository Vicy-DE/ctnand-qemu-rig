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
