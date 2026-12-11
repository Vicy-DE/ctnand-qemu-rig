# Power-cut campaign results

Each boot runs Debian 13's armmp kernel (6.12.121+deb13) in QEMU. It loads `simmlc`
(simulated MLC NAND, persistent across boots) and `mlcguard`, attaches UBI, mounts
UBIFS and verifies every file that earlier boots fsync'ed (sha256 manifest). It
then writes until `simmlc` injects a power cut, damaging pages as MLC does: an
interrupted upper-page program destroys its paired lower page. The next boot
verifies again.

| Campaign | Boots | Upper-page cuts | Lower-page cuts | Erase cuts | Verify failures | Files verified at last boot |
|---|---|---|---|---|---|---|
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
the guest restarts). The pairing scheme (distance 3) is assumed, not yet confirmed
on the real chip.

Per-boot data: `<campaign>.summary.tsv`.
