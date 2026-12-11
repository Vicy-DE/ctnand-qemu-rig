# Boot time before and after the optimization pass

Measured with `tools/bench-boot.sh -r 5 runs/guard-200-v2/disk.img`: the fixed
cost of one boot (QEMU start, kernel boot, module load, UBI attach, UBIFS
mount with recovery, full volume read, verification of 5361 manifest records
over 32 files, clean shutdown) with no workload. Every repetition boots a
fresh copy of the disk left behind by the 200-boot campaign, so the work is
identical. Host: 16 threads, QEMU 10.2.1 (TCG), other load present.

| Kernel command line | Boots (s) | Median |
|---|---|---|
| before: `console=ttyAMA0 panic=-1 oops=panic` | 8.846 8.639 8.502 8.853 8.873 | **8.85 s** |
| after: the same plus `quiet cryptomgr.notests` | 7.445 7.298 11.163 7.162 7.297 | **7.30 s** |

Result: 1.55 s (18 %) less per boot. The 11.2 s outlier is host load.

Where the remaining 7.3 s go (guest clock, one boot):

| Phase | Seconds |
|---|---|
| QEMU start and kernel self-decompression (before the first kernel message) | about 1.5 |
| kernel boot until `/init` | 0.9 |
| `/init` start-up, including `busybox --install` | 0.1 |
| eight stock Debian modules (signature check each) | 0.7 |
| `simmlc` and `mlcguard` load, pool scan | 0.3 |
| UBI attach | 0.2 |
| UBIFS mount with recovery | 0.8 |
| read of the whole UBI volume (208 MiB) | 0.9 |
| manifest verification (sha256 of 32 files) | 1.5 |

What was tried and not adopted: pre-creating the busybox applet links at build
time saves 0.04 s and is not worth a second list of applets. The rest of the
time is the test itself (recovery, volume read, verification) or would need a
different kernel image. A campaign boot additionally runs the workload until
the cut, a random 1 to 1500 flash operations, which is why campaign boots
average more than this fixed cost. Campaigns use one flash image each and are
independent, so several can run in parallel with different seeds.
