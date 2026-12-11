# Test log of the cleanup pass (2026-12-11)

One line per test run, in order. Campaign tables are in [RESULTS.md](RESULTS.md).

| Test | Command | Result |
|---|---|---|
| Module build, W=1 | `make` | `simmlc.ko`, `mlcguard.ko` (pinned `dc3a7ab`): 0 warnings, modcheck `RESULT: OK` |
| Boot time | `tools/bench-boot.sh -r 5 runs/guard-200-v2/disk.img` | median 8.85 s before, 7.30 s after, see [boot-time.md](boot-time.md) |
| Smoke campaign | `make campaign N=3 SEED=3` | 3 boots, 3 VERIFY PASS, 3 cuts (1 upper page), 25 s |
