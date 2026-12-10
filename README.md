# ctnand QEMU power-cut rig

End-to-end test of **real Debian 13 armhf kernel code** (UBI, UBIFS, MTD core)
on top of `mlcguard` on top of a simulated, persistent MLC NAND (`simmlc`) with
power-cut injection. Every power cut is a real QEMU exit; data must survive
into the next boot.

```
 guest (qemu-system-arm -M virt, Debian linux-image-6.12.121+deb13-armmp)
   UBIFS  (fsync'ed workload + sha256 manifest)
   UBI    (stock Debian ubi.ko / ubifs.ko)
   mlcguard  "rootfs" MTD, type NANDFLASH        <- module under test
   simmlc    "simmlc" MTD, type MLCNANDFLASH     <- test-only simulator
   /dev/vda  virtio-blk  ==  host file runs/<campaign>/disk.img
```

## Prerequisites

To run: `sudo apt install qemu-system-arm` (the only package you need; it is
already installed on this PC: QEMU 10.2.1). `timeout` comes from coreutils.

To rebuild (all already present here): `arm-linux-gnueabihf-gcc`, `make`,
`curl`, `dpkg-deb`, `xz`, `cpio`, `fakeroot`, `python3`. Nothing is installed
or loaded on the host; kernel modules are only ever loaded inside QEMU.

## Quick start

```
./build-all.sh                       # fetch debs (sha256-pinned), KDIR, modules, initramfs
./run-once.sh -f -m slcemu -N        # one interactive boot, no cut (Ctrl-A x quits)
./run-campaign.sh -n 20              # 20 boots, UBI on mlcguard, random cuts
./run-campaign.sh -n 20 -m passthrough   # control: same with mlcguard passthrough=1
./run-campaign.sh -n 20 -m slcemu    # rig baseline without mlcguard (should always pass)
```

`build-modules.sh` builds `mlcguard.ko` from a *copy* of `../../mlcguard`
(into `build/mlcguard`) when that directory has a `Kbuild` or `Makefile`;
re-run `./build-modules.sh && ./build-initramfs.sh` after mlcguard changes.

## Files

| file | purpose |
|---|---|
| `fetch-debs.sh` | downloads 8 pinned packages from deb.debian.org into `dl/<name>/`, checks sha256, `dpkg-deb -x` (no maintainer scripts) |
| `build-kdir.sh` | assembles `kdir/` = Debian headers-armmp + headers-common + **amd64** kbuild tools |
| `build-modules.sh` | builds `simmlc.ko` (+ `mlcguard.ko`), strips debug info, runs `tools/modcheck.py` |
| `tools/modcheck.py` | offline modinfo: vermagic vs stock `ubi.ko`, every `__versions` CRC vs `Module.symvers` and vs the stock module |
| `build-initramfs.sh` | `out/initrd.img` + `out/vmlinuz`; contents listed in `out/initramfs-contents.txt` |
| `initramfs/init` | guest PID 1: modules, simmlc, mlcguard, UBI attach/format, verify, arm cut, workload |
| `simmlc/simmlc.c` | the NAND simulator module |
| `run-once.sh`, `run-campaign.sh` | host runners; `config.sh` holds versions and the QEMU command |

Package versions: linux-image/headers `6.12.121+deb13-armmp` (6.12.121-1,
trixie-security, the newest 6.12 in the archive), linux-headers-common and
linux-kbuild (amd64) of the same version, busybox-static 1:1.37.0-6+b9,
mtd-utils 1:2.3.0-1, libc6 2.41-12+deb13u6, coreutils 9.7-3 (only its `sync`,
installed as `/usr/bin/fsync`, because Debian's busybox lacks an fsync applet).

## Modes (`-m`, or kernel arg `rig.mode=`; `CONTROL=passthrough` also works)

| mode | UBI attaches to | expected |
|---|---|---|
| `guard` (default) | mlcguard `rootfs` (lower=simmlc) | VERIFY PASS every boot |
| `passthrough` | mlcguard `rootfs` with `passthrough=1` | failures (paired-page damage reaches UBI/UBIFS) |
| `direct` | raw MLC simmlc | `ubi: refuse attaching mtd0 - MLC NAND is not supported` |
| `slcemu` | simmlc `slc_mode=1`: SLC NAND using lower pages only | VERIFY PASS every boot (rig baseline) |
| `slcpart` | simmlc as kernel `MTD_SLC_ON_MLC_EMULATION` partition | fails after the first cut, see "Findings" |

## What one boot does

1. `insmod` Debian modules (virtio_mmio, virtio_blk, crc16, zlib_deflate,
   deflate, zstd, ubi, ubifs), then `simmlc disk=/dev/vda`, then `mlcguard
   lower=simmlc name=rootfs pool_blocks=16 [passthrough=1]` (no `allow_slc`:
   simmlc is MLC). mlcguard binds asynchronously, so /init polls `/proc/mtd`
   for `rootfs` (up to 60 s; a timeout on a non-fresh disk is a VERIFY FAIL).
   `pool_blocks` is a format-time constant: keep `rig.pool` fixed per disk.
2. First boot only (simmlc reports `fresh=1` because the disk had no header):
   `ubiformat`, `ubiattach`, `ubimkvol -N rootfs -m`. Later boots never
   reformat: an attach or mount failure is a `VERIFY FAIL`.
3. Mount UBIFS, read the whole UBI volume once (`dd if=/dev/ubi0_0`, so UBI
   scrubs pages that mlcguard still serves from patches; prints
   `RIG: VOLREAD ok|ERROR`), verify the manifest, print `RIG: VERIFY PASS <commits> ...` or
   `RIG: VERIFY FAIL ...`, then `MLCGUARD-STATS` / `SIMMLC-STATS` lines
   (debugfs `mlcguard/*/stats`, `simmlc/simmlc/stats`).
4. Arm `cut_random=<cutmax>` and loop: write a random-size file (1 B..256 KiB,
   1/3 compressible), then either atomic replace (`I` record, fsync tmp,
   rename, fsync dir) or in-place rewrite (`W` record, truncate+write,
   fsync); append `C <path> <sha256>` to `MANIFEST` and fsync it; print
   `COMMIT ...`.

Verification rules: a committed path must have its last committed sha256, or
the sha of an atomic replace issued later (old-or-new), or, after an
unfinished in-place rewrite, any content but "missing". The host additionally
checks that the number of `C` records never drops below
`previous VERIFY count + COMMIT lines printed in the previous boot`.

The campaign stops at the first `VERIFY FAIL`, `SIMMLC RULE VIOLATION`,
setup failure, kernel panic, or timeout (`-k` keeps going). Per-boot logs
are `runs/<dir>/boot-NNN.log`, one line per boot in `summary.tsv` (incl.
mlcguard `patches_created/patches_live` after verify; about one patch per boot
is expected after a cut and is harmless). Exit code:
0 = all passed, 1 = failure, 2 = setup problem (e.g. QEMU missing).

Kernel args: `rig.seed rig.cutmax rig.cutkind rig.nocut=1 rig.blocks rig.files
rig.maxsize rig.iter rig.pool (mlcguard pool_blocks, default 16; mlcguard's own
default 128 would consume the whole 128-block simmlc) rig.guardargs=a=1,b=2
rig.trace=1 rig.shell=1`.

## simmlc (test-only module, drives no hardware)

* `MTD_MLCNANDFLASH`, writesize 8192, 256 pages/block, `blocks=` (128 = 256 MiB),
  oobsize 128 with an AUTO layout of 32 free bytes at offset 2;
  `_read_oob/_write_oob/_erase/_block_isbad/_block_markbad`; also registers
  the pairing via `mtd_set_pairing_scheme()`.
* **Assumed pairing (dist3)**: lower = 0 and odd pages except the last;
  upper = even pages >= 2 plus the last; partner(2)=0, partner(255)=253,
  partner(n)=n-3. Checked by a self-test at load. Note that the kernel's own
  `dist3_pairing_scheme` treats the last page differently (get_info calls
  it lower). The real Cubietruck chip's pairing is still an assumption.
* **Rules**: strictly ascending programs within a block, each page once per
  erase; no programs after an interrupted erase until re-erased; no programs
  into bad blocks. Violations print `SIMMLC RULE VIOLATION` plus a stack dump.
* **Damage model** at the cut op: upper-page program damages the target and its
  partner lower page; lower-page program damages the target; erase leaves
  each page randomly erased or damaged (`erase_damage_pct=50`) and flags the
  block as needing re-erase. Damaged pages read back as garbage with
  `-EBADMSG` until erased. Then the store is synced and `emergency_restart()`
  is called (PSCI reset; QEMU exits because of `-no-reboot`).
* **Cut arming**: `/sys/module/simmlc/parameters/cut_after=N` (cut at the N-th
  program/erase op from now) or `cut_random=M` (seeded random N in [1, M]);
  `cut_kind=` mask selects which ops count (1 lower-page program, 2 upper-page
  program, 4 erase; default 7). Erases are rare (about 1 per 100+ programs),
  so use e.g. `-c 20 -- rig.cutkind=4` to aim cuts at erases.
  `seed=` makes campaigns reproducible (`boot i` uses `seed*1000+i`).
* **Persistence**: header, per-block table, per-page state bytes, OOB and data
  areas on `/dev/vda` (`disk=`), via `filp_open` + `kernel_read/kernel_write`
  in the block device's page cache and `vfs_fsync()` after every program,
  erase and markbad. QEMU uses `cache=unsafe`, so guest flushes are cheap
  while all completed writes still reach the host file (it is not crashed).
* debugfs `simmlc/<name>/stats`: ops, programs, erases, ECC failures,
  violations, cut state, damaged pages, bad blocks, max erase count.

## What this tests, and what it does not

Tested: the real Debian 6.12 UBI/UBIFS/MTD code paths and the mlcguard
module, unclean-shutdown recovery on every boot, fsync durability as seen
by applications, paired-page loss on interrupted upper-page programs,
interrupted erases, and NAND programming-order rules.

Not tested / simplified:
* Cuts happen only at op boundaries; every earlier op is fully durable (no
  write cache, no reordering). Damage is all-or-nothing per page: no
  "weak but readable" pages, no bitflips (`-EUCLEAN` never returned), no
  read disturb, retention loss or factory bad blocks.
* Only the partner lower page is hit by an upper-page cut; real chips can
  behave worse. The pairing scheme is the assumed dist3 one above.
* The sunxi NAND controller driver, its ECC and its OOB layout are not
  involved; CPU is a single cortex-a15 (`-M virt`), not the A20.
* Workload is one writer; no concurrent readers at the moment of the cut.

## Compiler note

Debian built the kernel with gcc-14; this host has `arm-linux-gnueabihf-gcc`
15.2. For these modules that is harmless: `CONFIG_GCC_PLUGINS` is off, the
per-task stack protector uses the TLS mode (no plugin), no RANDSTRUCT/LTO/CFI,
vermagic does not encode the compiler, and modversion CRCs come from
`genksyms` on preprocessed source (verified equal to `Module.symvers` and to
the stock modules). Debian's Makefile sets `DEBIAN_KERNEL_NO_CC_VERSION_CHECK`,
so there is no mismatch warning. Modules are unsigned: the kernel logs
"module verification failed" and taints (O, E); `MODULE_SIG_FORCE` is off.

## Results (2026-12-10, QEMU 10.2.1, mlcguard sources as in `out/logs/mlcguard-src.sha256`)

| run dir (`runs/`) | mode | boots | result |
|---|---|---|---|
| `once` | direct | 1 | `ubi: refuse attaching mtd0 - MLC NAND is not supported` (expected) |
| `slcemu-20` | slcemu | 20 | 20/20 VERIFY PASS, 20 cuts (lower-page programs) |
| `slcpart-3` | slcpart | 2 | boot 2 VERIFY FAIL (mount), see below |
| `guard-20` | guard (before the async-bind wait / volume read) | 20 | 20/20 VERIFY PASS, 9 upper-page cuts |
| `guard-20-final` | guard | 20 | 20/20 VERIFY PASS, 4 upper-page cuts, 0 rule violations, patches 1/0 per boot |
| `guard-erasecut-10` | guard, `rig.cutkind=4 -c 15` | 10 | 10/10 VERIFY PASS, all 10 cuts on erases (6 pool, 4 data blocks) |
| `passthrough-20` | passthrough | 5 | boots 1-4 PASS; boot 4 cut an upper page (block 72 page 134, partner 131); boot 5 VERIFY FAIL: UBIFS `corruption -3`, `LEB 18 scanning failed`, mount fails |

## Findings so far

* `direct`: UBI refuses the raw MLC device, as expected.
* `passthrough`: the first interrupted upper-page program destroys an
  already-fsync'ed lower page and UBIFS can no longer mount: the control
  shows the failure that mlcguard is meant to prevent.
* `guard`: no failure and no programming-order violation in 50 boots /
  50 cuts (13 on upper pages, 10 on erases).
* `slcpart`: the kernel's `MTD_SLC_ON_MLC_EMULATION` path
  (`mtd_io_emulated_slc()`) stops at the first `-EBADMSG` page and returns a
  short `retlen`. That triggers `WARN mtdcore.c:1533`; UBI converts the
  error to `-EIO`, and UBIFS recovery fails to mount after one interrupted
  lower-page program. So an "slc-mode" partition is not a safe alternative
  for UBIFS power-cut recovery on 6.12.
* `slcemu` (ideal SLC): all boots pass, which validates the rig, the
  workload and the verifier against false failures.
