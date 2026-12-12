# ctnand-qemu-rig

A power-cut test rig for MLC NAND flash, without the flash. It boots a stock
Debian ARM kernel in QEMU on top of a simulated MLC NAND, cuts the power in
the middle of a write, boots again and checks that every file an application
had `fsync`'ed is still there. Then it does that again, hundreds of times, on
the same simulated chip.

It exists to test [`mlcguard`](https://github.com/Vicy-DE/mlcguard), a Linux
MTD driver that makes UBI/UBIFS safe on raw MLC NAND. The simulated chip
pairs its pages the way the Cubietruck's SK Hynix H27UCG8T2ATR-BC was
measured to (couples of pages, see "The damage model" below). Current state
on that model: 250 boots with an injected power cut in guard mode (116 of
the cuts on an upper couple) plus 30 boots without cuts, 0 lost files. The
same campaign without the protection loses the file system after the first
cut that hits an upper couple, and `mlcguard` with single-page write units
loses it without any cut, as it did on the board. Details:
[results/RESULTS.md](results/RESULTS.md).

## The problem: paired pages

An MLC NAND cell stores two bits, and the two bits belong to two different
pages. The "lower" page is programmed first, the "upper" page later, into the
same cells. If power fails while the upper page is being programmed, the
cells are left in an undefined state and the lower page is lost too. That
lower page may hold data written long before, data the file system already
reported as safely on flash.

On the Cubietruck's chip the unit of pairing is not a page but a couple of
pages, the two halves of a word line: an interrupted program of an upper
couple can take a whole lower couple with it (inferred from the shared
cells, not yet seen with a real power cut), and the first page of an upper
couple cannot even be read until its second page is written (measured).
`mlcguard` therefore writes couples (`unit_pages=2`).

UBI and UBIFS assume that a power cut damages only the page being written.
On MLC NAND that assumption is wrong, which is why mainline UBI refuses to
attach to MLC devices at all. `mlcguard` sits between the raw MLC device and
UBI and presents a device on which the assumption holds again: before it
programs an upper page, it writes a copy of the partner lower page to a
backup pool, and after a power cut it serves the damaged lower page from that
copy until UBI has moved the data away.

Paired-page loss is hard to test on hardware: the cut has to land inside a
window of about a millisecond, and a real chip does not tell you which
pages it damaged. The simulator makes every cut land on a program or erase
operation and records exactly what it destroyed.

## Architecture

```
 host                                     guest: qemu-system-arm -M virt (TCG)
 ----                                     -----------------------------------
 run-campaign.sh                          Debian 13 kernel 6.12.121 armmp (stock binary)
   boots QEMU N times,                      /init        workload, sha256 manifest, verification
   parses each console log                  UBIFS        stock Debian module
                                            UBI          stock Debian module
                                            mlcguard     module under test, exports SLC-like "rootfs"
                                            simmlc       simulated MLC NAND with power-cut injection
 runs/<campaign>/disk.img  <-- virtio-blk --  /dev/vda   the "flash chip", persistent across boots
```

- **Kernel, UBI, UBIFS, MTD core** are the unmodified Debian binaries from
  `linux-image-6.12.121+deb13-armmp`. Nothing is rebuilt or patched.
- **`mlcguard`** is built from source against Debian's headers.
- **`simmlc`** ([simmlc/simmlc.c](simmlc/simmlc.c)) is a test-only MTD driver
  that drives no hardware. It keeps the flash content in a disk image, checks
  the NAND programming rules and injects the power cuts.
- **`/init`** ([initramfs/init](initramfs/init)) is a shell script running as
  PID 1 on busybox. It is the whole in-guest test.
- A **power cut** is real for the guest: `simmlc` applies the damage, calls
  `emergency_restart()`, and QEMU exits. No unmount, no sync, no shutdown
  code runs. The next boot sees the flash as the cut left it.

### One boot

1. Load the stock modules, `simmlc` and `mlcguard`; attach UBI; mount UBIFS.
   Only the very first boot on a fresh image formats. Later, a failed attach
   or mount is a test failure.
2. Read the whole UBI volume once, then verify the manifest (below) and print
   `RIG: VERIFY PASS` or `RIG: VERIFY FAIL`.
3. Arm a power cut at a random flash operation within the next 1500.
4. Run the workload until the cut fires. Per iteration: write a file of
   random size (1 byte to 256 KiB, one third compressible), `fsync` it, then
   either atomically replace an existing file (rename plus directory `fsync`)
   or rewrite one in place, and print a `COMMIT` line once the `fsync` of the
   manifest returned.

### What counts as a failure

The manifest is an append-only, `fsync`'ed log with one intent record before
each operation and one commit record after it. On the next boot a committed
file must hold exactly its last committed content (sha256). Two exceptions
follow from POSIX, not from leniency: if an atomic replace was started but
not committed, old or new content is correct, and if an in-place rewrite was
started but not committed, any content is accepted but the file must exist.

The host checks independently that no commit record was lost: the number of
commit records found by a boot must be at least the number found by the
previous boot plus the `COMMIT` lines the previous boot printed.

A campaign stops at the first boot that shows any of: `VERIFY FAIL`, a NAND
programming-rule violation reported by `simmlc`, a setup failure, a kernel
panic, a timeout, or a log without any rig marker. In a reboot campaign
(below) also: an orderly reboot or power-off that does not come down
(`HANG`), and a boot in which `mlcguard` promotes a backup although the
previous boot ended in order (`UNCLEAN-ATTACH`).

### Orderly reboots

`make reboot` (`run-campaign.sh -E reboot|poweroff|mixed`) ends every boot
the way `systemctl reboot` ends a system whose root is on the NAND: no
unmount and no `sync(2)`, UBIFS mounted, the backup log of `mlcguard` open,
then `reboot(2)`. The kernel runs its reboot notifiers. One of them is the
MTD core's, which calls the `_reboot` hook of every MTD device in the order
the devices were registered; the raw NAND layer's hook (`nand_shutdown()`)
makes every later operation on the chip sleep for ever. `simmlc` does the
same since 2026-12-12 (`shutdown=0` turns it off): after its hook ran, an
operation logs `SIMMLC OPERATION AFTER SHUTDOWN` with a stack trace and
never returns.

This is the test for a stacked driver that writes at reboot. `mlcguard`
up to 7e6d7d4 wrote its CLEAN record from its own `_reboot` hook, which the
MTD core calls after the one of the lower device: on the board every
orderly reboot hung there. The rig did not see it because `simmlc` had no
`_reboot` hook and took writes until the reset, and because the boots of
the no-cut campaigns unmount before they power off, which leaves nothing
to write at the reboot.

A boot passes if it comes down, and the next boot must find the log closed.
The summary also says at how many reboots `mlcguard` programmed something
between the last workload write and the shutdown of the chip (its CLEAN
record); a campaign in which that never happened fails as vacuous.

## Running it

Host requirements: an x86-64 Linux with `qemu-system-arm`,
`arm-linux-gnueabihf-gcc`, `make`, `git`, `curl`, `dpkg-deb`, `xz`, `cpio`,
`fakeroot` and `python3`. On Debian or Ubuntu these are the packages
`qemu-system-arm gcc-arm-linux-gnueabihf make git curl dpkg xz-utils cpio
fakeroot python3`. No root is needed. Nothing is installed on the host, and
no kernel module is ever loaded on the host: all of that happens inside QEMU.

```
make                      # fetch pinned inputs (76 MB), build modules and initramfs
make campaign N=50        # 50 boots with power cuts on mlcguard; must pass every boot
make nocut N=20           # 20 boots without power cuts (regression); must pass every boot
make reboot N=20          # 20 boots ending in an orderly reboot or power-off; none may hang
make control              # the same without protection; succeeds if it FAILS to verify
make baseline             # the same on ideal SLC, without mlcguard; validates the rig
make once                 # one interactive boot without a cut (Ctrl-A x quits QEMU)
make help                 # all targets and variables
```

`make campaign` takes `N` (boots), `SEED`, `CUTMAX`, `MODE`, `PAIRING`
(`eo`, the default, or `dist3`, see the damage model below), `UNIT`
(`mlcguard`'s `unit_pages`; by default the one that matches the pairing: 2
for `eo`, 1 for `dist3`), `OUTDIR` and `ARGS` (extra kernel arguments). The
scripts behind the targets have more options; each prints them with `-h`:

| Script | Purpose |
|---|---|
| `fetch-debs.sh` | download the eight pinned Debian packages, check sha256, extract with `dpkg-deb -x` |
| `fetch-mlcguard.sh` | provide the `mlcguard` sources (see below) |
| `build-kdir.sh` | assemble Debian's out-of-tree module build tree under `kdir/` |
| `build-modules.sh` | build `simmlc.ko` and `mlcguard.ko`, then check them with `tools/modcheck.py` |
| `build-initramfs.sh` | assemble `out/initrd.img` and copy `out/vmlinuz` |
| `run-campaign.sh` | N boots on one persistent flash image, with result parsing |
| `run-once.sh` | one interactive boot |
| `tools/modcheck.py` | offline ABI check: vermagic and every symbol CRC against Debian's `Module.symvers` and a stock module |
| `tools/bench-boot.sh` | measure the fixed cost of one boot |

A boot takes 7 to 12 seconds, so 50 boots take about 8 minutes. Campaigns are
independent of each other (one flash image each), so several can run in
parallel with different `SEED` and `OUTDIR` values. A campaign is
reproducible in its cut positions: boot *i* uses seed `SEED * 1000 + i`.

### Where `mlcguard` comes from

First match wins:

1. `MLCGUARD_SRC=/path/to/mlcguard make` uses that directory.
2. A checkout at `../mlcguard`, next to this repository, is used as it is.
   This is the layout of the umbrella repository `cubietruck-nand`.
3. Otherwise the pinned commit (`MLCGUARD_COMMIT` in `config.sh`) is fetched
   from GitHub into `dl/`, and the checked-out commit id is verified.

The sources are only read. Each build works on a copy under `build/`, and
`out/logs/mlcguard-origin.txt` records what was built. After changing
`mlcguard`, run `make build`.

## Reading the results

Each campaign writes to `runs/<name>/`:

- `summary.tsv`: one line per boot.
- `boot-NNN.log`: the complete console log of that boot.
- `disk.img`: the simulated flash, for a post-mortem or to continue with `-r`.

```
boot  status  verify  commits  cut_op  cut_damage                                                                                                  guard_patches  sim_reads  secs
1     CUT     0       103      5099    upper page program block 68 page 205 -> damaged pages 205 (target), 204 (first half of the word line), 198 and 199 (partner lower couple)  0/0  0/0/0  35
2     CUT     103     37       1884    upper page program block 78 page 60 -> damaged pages 60 (target), 54 and 55 (partner lower couple)  1/0  0/0/0  29
```

| Column | Meaning |
|---|---|
| `status` | `CUT`: verified, then ended by the power cut (the normal case). `CLEAN`: workload ended without a cut. `REBOOT`, `POWEROFF`: ended by an orderly reboot or power-off (`-E`). `VERIFY-FAIL`, `VIOLATION`, `SETUP-FAIL`, `PANIC`, `TIMEOUT`, `HANG`, `UNCLEAN-ATTACH`, `UNKNOWN`: failures. |
| `verify` | commit records found and verified at the start of this boot; `-` if verification did not pass |
| `commits` | operations committed by this boot before the cut |
| `cut_op`, `cut_damage` | the flash operation the cut landed on, and the pages `simmlc` destroyed |
| `guard_patches` | `mlcguard` statistics after verification: patches created / patches still live. A patch is a page served from its backup copy; one per boot after a cut is normal. |
| `sim_reads` | `simmlc` read effects up to the verification (`eo` only): reads of an open upper couple (uncorrectable) / of its lower partner (bitflips) / of a weak newest couple (bitflips) |

(From `./run-campaign.sh -n 4 -s 5 -- rig.cutkind=2`, cuts aimed at upper
pages.) Both cuts hit an upper couple, so the partner lower couple, written
earlier, was destroyed as well: pages 198 and 199 in boot 1, which boot 2
then verified with all 103 commits intact, and pages 54 and 55 in boot 2. An upper-page cut followed by a passing boot is one proof of
the protection; the campaigns collect a few hundred of them.

[results/RESULTS.md](results/RESULTS.md) has the table of all campaigns run
so far, with the per-boot summaries next to it.

## The damage model and its limits

`simmlc` models a 2-bit MLC NAND with 8 KiB pages and 256 pages per block.
It has two pairing models, chosen with `PAIRING=` (`make`), `-p`
(`run-campaign.sh`) or `rig.pairing=` (kernel command line).

### `eo` (default): the SK Hynix H27UCG8T2ATR-BC as measured

This is the chip of the Cubietruck, measured on the board on 2026-12-12
(design `02b-mlc-design.md` §2.4 of the umbrella repository). Each word line
is programmed in two halves, so the pages come in **couples** (2j, 2j+1):

| Pages | Role | Partner lower couple |
|---|---|---|
| 0-1, 2-3 | lower couple | - |
| 4k+2, 4k+3 (k ≥ 1) | lower couple | - |
| 4, 5 | upper couple | 0, 1 |
| 4k, 4k+1 (2 ≤ k ≤ 63) | upper couple | 4k−6, 4k−5 |
| 254, 255 | upper couple | 250, 251 |

With a couple as one unit this is the distance-3 rule of the old model over
128 units per block, which is why `mlcguard` handles the chip with
`unit_pages=2`. `simmlc` implements both models as that one rule over units
of 1 or 2 pages, registers it with the MTD core, and checks at load time
that it agrees with the measured table written out page by page.

Read behaviour, measured and modelled:

- **Open upper couple.** The first page of an upper couple cannot be read
  until the second page of the couple is programmed: it returns garbage and
  `-EBADMSG`. Its lower partner page reads correct data with bitflips at the
  threshold (`-EUCLEAN`). Programming the second page repairs both. This is
  the failure of the first installation on the board, without any power cut:
  UBI and UBIFS leave blocks ending on such a page.
- **Weak newest couple.** The first page of the newest upper couple of a
  block (nothing programmed after it, which includes the last couple of a
  full block) reads correct data, but with up to 40 bitflips per 1024 bytes;
  in 4 of 252 measured reads that was at or above the threshold of 30. Such
  a read returns `-EUCLEAN` with probability `weak_permille`/1000 (default
  16, `rig.weak=`). UBI scrubs a block on `-EUCLEAN`; `mlcguard` since
  `7e6d7d4` does not report it for an open block.

### `dist3`: the old model, kept for comparison

Single pages: page 0 and the odd pages are lower pages; the even pages from
2 on and the last page are upper pages; the partner of upper page *n* is
lower page *n* − 3 (page 0 for page 2). No read effects. This was the
assumption before the chip was measured, and it is wrong for this chip. The
kernel's own `dist3_pairing_scheme` differs for the last page of a block,
which it treats as a lower page.

### Power cuts

When the armed countdown expires on a flash operation, that operation is not
carried out. Instead:

| Cut during | Effect |
|---|---|
| upper-page program | target page **and its partner lower unit** become unreadable: `eo` both pages of the partner lower couple, `dist3` the partner page |
| lower-page program | target page becomes unreadable |
| `eo`: program of the second page of a couple | in addition, the first page of the couple (the other half of the word line) becomes unreadable |
| block erase | each page of the block ends up erased or unreadable, at random; the block must be erased again |

An unreadable page returns garbage and `-EBADMSG` (uncorrectable ECC error)
until its block is erased. `simmlc` also enforces the NAND programming rules
and reports a violation if pages of a block are not programmed in ascending
order, if a page is programmed twice, or if a half-erased block is used.

What the model does not cover:

- **The cut damage on the real chip was not measured.** That an interrupted
  upper-couple program destroys the partner lower couple follows from the
  shared cells, and that the second half of a word line takes the first half
  with it is inferred the same way. Neither was observed with a real power
  cut. Damage outside the word line (neighbouring word lines) is not
  modelled.
- **Cuts fall between operations.** Everything before the cut operation is
  fully on flash, and the cut operation is fully lost. A real cut can also
  leave a page partly programmed.
- **No weak-but-readable pages after a cut.** A page is either intact or
  uncorrectable after a cut. On a real chip an interrupted program can leave
  a page that reads back correctly today and fails later. Bitflips occur only
  in the two measured `eo` cases above, at their worst measured level (the
  open first page is always uncorrectable, its partner always reports
  bitflips). There is no read disturb, no retention loss and no factory bad
  blocks, and no read-retry.
- **No NAND controller.** The controller driver, its ECC and its OOB layout
  are not part of the test (`simmlc` has 128 OOB bytes per page, the chip
  640). The CPU is a single emulated Cortex-A15.
- **One writer.** No concurrent readers or writers at the moment of the cut.

`slc_mode` (the ideal-SLC baseline) uses only the lower pages of the chosen
model, and a cut there damages only the target page.

So a passing campaign shows that `mlcguard`, UBI and UBIFS together recover
from clean paired-page loss at any operation boundary, on the pairing the
chip was measured to have. It does not replace power-cut testing on the
real board.

## Controls

A test that cannot fail proves nothing, so the rig comes with five controls.

**Passthrough: the failure the protection prevents.**

```
make control N=20
```

This runs the identical campaign with `mlcguard passthrough=1`, which
forwards all operations unprotected. It fails at the first boot after an
upper-page cut destroyed a lower page that UBIFS needed, typically with
`UBIFS error ... corruption` and a failed mount. `make control` succeeds only
if that `VERIFY-FAIL` happens. With about one cut in three landing on an
upper page, 20 boots are enough.

**Ideal SLC: no false alarms.**

```
make baseline N=20
```

Here `simmlc` exports only the lower pages as an SLC device and `mlcguard` is
not loaded. Power cuts still happen, but paired-page loss cannot. Every boot
must pass. This validates the workload and the verifier.

**Single-page write units: the board's failure.**

```
./run-campaign.sh -u 1 -x -n 10            # with power cuts
./run-campaign.sh -u 1 -N -x -n 10         # without any power cut
```

`mlcguard` with `unit_pages=1` writes single 8 KiB pages, as on the board's
first installation. On the measured chip that loses data without any power
cut: UBI and UBIFS leave blocks ending on the first page of an upper couple,
which cannot be read until its second page is written. In the rig UBI's
volume table (pages 2-4 of its block) ends on page 4, and the first boot
after the format cannot attach UBI. With `PAIRING=dist3` the same
configuration passes, which is why the old model never showed it.

**The reboot order: the hang of the board.**

```
git clone -q https://github.com/Vicy-DE/mlcguard /tmp/mlcguard-old
git -C /tmp/mlcguard-old checkout -q 7e6d7d4
MLCGUARD_SRC=/tmp/mlcguard-old make build
./run-campaign.sh -E reboot -n 3 -t 300      # HANG at boot 1
```

`mlcguard` 7e6d7d4 writes its CLEAN record from the MTD `_reboot` hook,
after `simmlc` shut the chip down: the reboot never completes, the log
shows `SIMMLC OPERATION AFTER SHUTDOWN: program by reboot` and, after 120 s,
the hung-task report with the stack of the board (`mlcg_reboot` ->
`mg_sync` -> lower write). With `-- rig.simargs=shutdown=0` (`simmlc`
without the hook, as it was) the same module reboots, which is why the rig
had not seen it. A second control builds the fixed `mlcguard` with its
notifier in the wrong place (`./build-modules.sh
KCFLAGS=-DMLCG_REBOOT_PRIORITY=-1`): the reboot completes after the
notifier's 10 s timeout, and the next boot is an `UNCLEAN-ATTACH`.

**Kernel `slc-mode` partitions: a finding.**

```
./run-campaign.sh -m slcpart -n 5 -x
```

The kernel has its own way to use MLC NAND safely, the `slc-mode` partition
flag (`MTD_SLC_ON_MLC_EMULATION`). On 6.12 it does not survive this test:
after a single cut on a page program the next mount fails. The emulation
stops reading at the first uncorrectable page and returns a short read; that
triggers a `WARN` in `mtdcore.c`, UBI turns it into `-EIO`, and UBIFS
recovery gives up. The campaign ends in `VERIFY-FAIL` at the boot after the
first cut; `-x` makes that expected outcome the exit code 0.

`MODE=direct` shows the starting point: UBI refuses to attach to a raw MLC
device.

## Pinned inputs

Every input is pinned and verified, so a build today and a build next year
use the same bytes:

- Debian packages by sha256, listed in [fetch-debs.sh](fetch-debs.sh);
- `mlcguard` by commit id, in [config.sh](config.sh).

The built modules are checked against the kernel they will be loaded into:
`tools/modcheck.py` compares the vermagic string and every imported symbol's
CRC with Debian's `Module.symvers` and with a stock Debian module.

### Updating the pins

The kernel packages come from `debian-security`, whose pool drops old kernel
versions after a while. `fetch-debs.sh` therefore falls back to
`snapshot.debian.org`, which keeps every package version permanently, so the
current pins keep working. To move to a newer kernel:

1. List the candidates with their hashes (the kbuild and common-headers
   packages are in the `binary-amd64` index, the rest in `binary-armhf`):

   ```
   curl -s https://deb.debian.org/debian-security/dists/trixie-security/main/binary-armhf/Packages.xz |
       xz -dc | awk -v RS= '/^Package: linux-(image|headers)-[0-9.]+\+deb13-armmp\n/' |
       grep -E '^(Package|Version|SHA256):'
   ```

2. In `config.sh`, set `KABI` (for example `6.12.130+deb13`) and `DEBVER`
   (the package version, for example `6.12.130-1`).
3. In `fetch-debs.sh`, replace the sha256 of the four `linux-*` packages, and
   set `SNAPSHOT` to a date after the new packages were published.
4. Run `make distclean && make && make campaign && make control`.

All four kernel packages must have the same version: the modules are built
against the headers and loaded into the image, and `build-kdir.sh` and
`tools/modcheck.py` stop the build if they do not match. The other four
packages (busybox, mtd-utils, libc6, coreutils) only provide user-space tools
for the initramfs and can be updated independently in the same table. To test
another `mlcguard` commit, set `MLCGUARD_COMMIT` to its full id.

### Compiler

Debian built this kernel with gcc 14, and the modules here are built with
whatever `arm-linux-gnueabihf-gcc` the host has (gcc 15 in the recorded
runs). That is safe for this kernel configuration: it uses no GCC plugins, no
structure randomization, no LTO and no CFI, the vermagic string does not
include the compiler, and the symbol CRCs are computed from the preprocessed
source. `tools/modcheck.py` verifies the result. The modules are unsigned;
the kernel logs that and loads them, because signature enforcement is off.

## License

GPL-2.0-or-later, see [LICENSE](LICENSE). The Debian packages downloaded at
build time carry their own licenses and are not part of this repository.
