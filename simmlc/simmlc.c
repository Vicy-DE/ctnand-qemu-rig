// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * simmlc - TEST-ONLY MTD device that simulates an MLC NAND with paired pages
 * and power-cut damage, persisted on a block device (a virtio disk in QEMU).
 *
 * It drives no hardware. It only opens a block device (parameter "disk"), so
 * that the simulated flash content survives a restart of the virtual machine.
 *
 * Geometry (defaults): writesize 8192, 256 pages per block, oobsize 128 with
 * an AUTO-layout free region of 32 bytes (bytes 2..33); the block count is
 * the "blocks" parameter. (The real chip has 640 OOB bytes per page; the
 * smaller OOB area only shrinks the backing store.)
 *
 * Paired pages
 * ------------
 * An MLC cell stores two bits, and the two bits belong to two different
 * pages: a "lower" page, programmed first, and an "upper" page, programmed
 * later into the same cells. Programming the upper page moves charge in cells
 * that already hold the lower page. If power fails in the middle of that, the
 * cells are left in an undefined state and the lower page - data that was
 * written, and possibly fsync'ed, long before - is lost together with the
 * upper page.
 *
 * Two pairing models, chosen with the "pairing" parameter. Both are the same
 * distance-3 rule, applied to units of U pages (U = 1 or 2); with nu = ppb/U
 * units per block:
 *   lower units: 0 and all odd units except nu-1
 *   upper units: all even units >= 2, and nu-1
 *   partner(2) = 0, partner(nu-1) = nu-3, partner(u) = u-3 otherwise
 *
 * pairing=eo (default): the SK Hynix H27UCG8T2ATR-BC of the Cubietruck as
 *   measured on the chip on 2026-12-12. Each word line is programmed in two
 *   halves, so the pages come in couples (2j, 2j+1), U = 2:
 *
 *   page     0 1  2 3  4 5  6 7  8 9  10 11 ... 4k 4k+1 ... 250 251  252 253  254 255
 *   couple   L    L    U    L    U    L     ... U         ... L        U        U
 *   partner  -    -    0 1  -    2 3  -     ... 4k-6 4k-5 ... -      246 247  250 251
 *
 *   Measured read behaviour, modelled here:
 *   - the first page of an upper couple cannot be read (uncorrectable at the
 *     default read level) until the second page of the couple is programmed;
 *     until then its lower partner page reads with 15-40 bitflips per
 *     1024 bytes. Programming the second page repairs both.
 *   - the first page of the newest upper couple of a block (nothing
 *     programmed after it, also the last couple of a full block) reads with
 *     up to 40 bitflips per 1024 bytes: at or above the bitflip threshold
 *     (30) in 4 of 252 measured reads ("weak_permille", default 16).
 *
 * pairing=dist3: the old model of this rig, kept for comparison: single
 *   pages, U = 1 (page 0 and odd pages lower, even pages >= 2 and the last
 *   page upper, partner(n) = n-3). It has no read effects.
 *
 * Damage model
 * ------------
 * The "cut_after" / "cut_random" parameters arm a countdown over program
 * operations (one per page) and erase operations (one per block). The
 * operation on which the countdown expires is not carried out; instead:
 *
 *   upper-page program -> the target page AND its partner lower unit become
 *                         DAMAGED (dist3: the partner page; eo: both pages of
 *                         the partner lower couple, which share the word line)
 *   lower-page program -> the target page becomes DAMAGED
 *   eo, either program of the second page of a couple
 *                      -> the first page of the couple (the other half of the
 *                         word line) becomes DAMAGED too, if it was programmed
 *   block erase        -> every page of the block becomes ERASED or DAMAGED at
 *                         random (erase_damage_pct), and the block must be
 *                         erased again before it may be programmed
 *
 * Then the backing store is synced and emergency_restart() is called: for the
 * guest this is the power cut. A DAMAGED page reads back as garbage with
 * -EBADMSG (uncorrectable ECC error) until its block is erased.
 *
 * Limits of the model:
 *   - A cut falls between two flash operations: everything before the cut
 *     operation is fully durable, the cut operation itself is fully lost.
 *   - A page is either intact or uncorrectable after a cut. There are no
 *     weak-but-readable pages after a cut, no read disturb and no retention
 *     loss. Bitflips (-EUCLEAN, data intact) occur only in the two measured
 *     eo cases above.
 *   - eo: the damage of an interrupted upper-couple program was NOT measured
 *     with a real power cut. That it destroys the partner lower couple (both
 *     pages) follows from the shared cells; that the second half of a word
 *     line takes the first half with it is inferred the same way. Nothing
 *     outside the word line is damaged.
 *   - eo: the open-couple and weak-couple reads are modelled at their worst
 *     measured level: the open first page is always uncorrectable, its
 *     partner always reports bitflips at the threshold.
 *
 * Orderly reboot
 * --------------
 * Like the raw NAND layer (nand_base.c: mtd->_reboot = nand_shutdown), simmlc
 * has a _reboot hook. The MTD core calls it from a reboot notifier of
 * priority 0 on reboot, halt, power-off and kexec. From then on the chip is
 * shut down: every later operation logs "SIMMLC OPERATION AFTER SHUTDOWN"
 * once per caller and then sleeps for ever, as nand_get_device() does on a
 * suspended chip. A stacked driver that still writes at that point (from its
 * own _reboot hook, which runs after this one because its device was
 * registered later) hangs the reboot, here as on the board. shutdown=0
 * removes the hook (the behaviour of simmlc before 2026-12-12).
 *
 * Rules checked on every program (a violation logs "SIMMLC RULE VIOLATION"
 * plus a stack trace, and is counted):
 *   - pages of a block are programmed in strictly ascending order, each at
 *     most once per erase cycle
 *   - a block whose erase was interrupted is erased again before use
 *   - nothing is programmed into a block that is marked bad
 *
 * Backing store layout (native endian, 32-bit ARM only):
 *   0          header (struct sm_hdr), 4 KiB
 *   4 KiB      block table (struct sm_blk per block)
 *   aligned    page state table (1 byte per page, enum sm_page_state)
 *   aligned    OOB area (oobsize bytes per page)
 *   1 MiB al.  data area (writesize bytes per page)
 * Every program, erase and markbad is written through and vfs_fsync()ed
 * before it returns, so the store never lags behind what the MTD user saw.
 * The header records the pairing model; a store is only reopened with the
 * model it was created with.
 *
 * Rig-plumbing variants (not for testing mlcguard):
 *   slc_mode=1  export "<name>-slc", type NANDFLASH, using only the lower pages
 *               of the pairing model (erasesize halved) - an ideal SLC-on-MLC
 *               baseline: a cut damages only the target page
 *   slc_part=1  export "<name>-slc" as a kernel MTD_SLC_ON_MLC_EMULATION
 *               partition (exercises mtdcore's own SLC emulation)
 */
#define pr_fmt(fmt) "simmlc: " fmt

#include <linux/debugfs.h>
#include <linux/err.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/kernel.h>
#include <linux/log2.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/mtd/mtd.h>
#include <linux/mtd/partitions.h>
#include <linux/mutex.h>
#include <linux/random.h>
#include <linux/reboot.h>
#include <linux/sched/mm.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/vmalloc.h>
#include <linux/wait.h>

#define SM_MAGIC	"SIMMLC01"
#define SM_VERSION	3	/* 3: pairing model in the header */
#define SM_NONE		0xffff	/* sm_blk.last_prog: nothing programmed yet */

/* Pairing models ("pairing" parameter, sm_hdr.pairing). */
enum sm_pairing {
	SM_PAIR_DIST3	= 0,	/* single pages, distance 3 (the old model) */
	SM_PAIR_EO	= 1,	/* H27UCG8T2ATR-BC: couples of pages (word line halves) */
};

/* Bitflips reported for an eo page that reads with bitflips (>= threshold). */
#define SM_FLIPS	34
#define SM_THRESHOLD	30

/* What a read of a programmed page returns (enum sm_read_effect). */
enum sm_read_effect {
	RD_OK,		/* clean */
	RD_OPEN,	/* eo: first page of an open upper couple: uncorrectable */
	RD_PARTNER,	/* eo: lower partner of an open upper couple: bitflips */
	RD_WEAK,	/* eo: first page of the newest upper couple: bitflips */
};

/* Operation kinds, as bits of the "cut_kind" mask. */
#define SM_OP_LOWER	1	/* program of a lower page */
#define SM_OP_UPPER	2	/* program of an upper page */
#define SM_OP_ERASE	4	/* erase of a block */

/* State of one physical page (one byte per page in the backing store). */
enum sm_page_state {
	PS_PROGRAMMED	= 0x01,
	PS_DAMAGED	= 0x02,
	PS_ERASED	= 0xff,
};

/* Header of the backing store. */
struct sm_hdr {
	char magic[8];
	u32 version;
	u32 blocks, ppb, writesize, oobsize, oobfree;
	u32 loads;		/* module loads on this store ("boots") */
	u32 cuts;		/* power cuts injected so far */
	u32 violations;		/* rule violations so far */
	u64 total_ops;		/* program + erase ops over all loads */
	u32 slc_mode;		/* store was created with slc_mode=1 */
	u32 pairing;		/* enum sm_pairing (version >= 3) */
};

/* Per-block entry of the backing store's block table. */
struct sm_blk {
	u8 bad;
	u8 needs_erase;		/* last erase was interrupted */
	u16 last_prog;		/* highest programmed page, SM_NONE if none */
	u32 erase_count;
	u32 pad[2];
};

/* ---- module parameters ------------------------------------------------ */

static char *disk = "/dev/vda";
module_param(disk, charp, 0444);
MODULE_PARM_DESC(disk, "Backing block device (or file) for persistence");

static char *name = "simmlc";
module_param(name, charp, 0444);
MODULE_PARM_DESC(name, "MTD name to register");

static unsigned int blocks = 128;
module_param(blocks, uint, 0444);
MODULE_PARM_DESC(blocks, "Number of erase blocks (128 = 256 MiB)");

static unsigned int ppb = 256;
module_param(ppb, uint, 0444);
MODULE_PARM_DESC(ppb, "Pages per block (power of 2, >= 8)");

static unsigned int writesize = 8192;
module_param(writesize, uint, 0444);
MODULE_PARM_DESC(writesize, "Page size in bytes (power of 2)");

static unsigned int oobsize = 128;
module_param(oobsize, uint, 0444);
MODULE_PARM_DESC(oobsize, "OOB bytes per page");

static unsigned int oobfree = 32;
module_param(oobfree, uint, 0444);
MODULE_PARM_DESC(oobfree, "Free (AUTO layout) OOB bytes per page, at offset 2");

static bool reformat;
module_param(reformat, bool, 0444);
MODULE_PARM_DESC(reformat, "Discard existing backing store content");

static bool slc_mode;
module_param(slc_mode, bool, 0444);
MODULE_PARM_DESC(slc_mode, "Expose '<name>-slc' as SLC NAND using only lower pages (rig baseline)");

static bool slc_part;
module_param(slc_part, bool, 0444);
MODULE_PARM_DESC(slc_part, "Expose only a '<name>-slc' partition with MTD_SLC_ON_MLC_EMULATION (rig plumbing test)");

static unsigned int seed;
module_param(seed, uint, 0444);
MODULE_PARM_DESC(seed, "PRNG seed for cut_random and erase damage (0 = random)");

static unsigned int erase_damage_pct = 50;
module_param(erase_damage_pct, uint, 0644);
MODULE_PARM_DESC(erase_damage_pct, "Percentage of pages damaged by an interrupted erase");

static bool trace;
module_param(trace, bool, 0644);
MODULE_PARM_DESC(trace, "Log every program/erase");

static unsigned int cut_kind = 7;
module_param(cut_kind, uint, 0644);
MODULE_PARM_DESC(cut_kind, "Ops that count towards an armed cut: 1 lower-page program, 2 upper-page program, 4 erase (default 7 = all)");

static char *pairing = "eo";
module_param(pairing, charp, 0444);
MODULE_PARM_DESC(pairing, "Pairing model: eo = SK Hynix H27UCG8T2ATR-BC as measured (couples of pages, default), dist3 = old single-page distance-3 model");

static unsigned int weak_permille = 16;
module_param(weak_permille, uint, 0644);
MODULE_PARM_DESC(weak_permille, "eo: reads per 1000 of the first page of a block's newest upper couple that report bitflips at the threshold (measured: 16)");

static bool shutdown = true;
module_param(shutdown, bool, 0444);
MODULE_PARM_DESC(shutdown, "1 (default): shut the chip down on reboot, halt and power-off as the raw NAND layer does; later operations block for ever. 0: no _reboot hook");

static int fresh;
module_param(fresh, int, 0444);
MODULE_PARM_DESC(fresh, "1 if the backing store was (re)formatted by this load (read-only)");

static unsigned int cut_after;
static unsigned int cut_random;

/* ---- device state ------------------------------------------------------- */

static DEFINE_MUTEX(sm_lock);

static struct {
	struct mtd_info mtd;
	struct mtd_partition part;
	char partname[64];
	struct file *f;
	struct sm_hdr hdr;
	struct sm_blk *blk;
	u8 *state;
	u8 *oobbuf;
	u64 nr_pages;		/* physical pages */
	u64 nr_lpages;		/* pages exported to MTD users */
	u32 lppb;		/* exported pages per block */
	u32 model;		/* enum sm_pairing */
	u32 ushift;		/* log2 of the pages per pairing unit (dist3 0, eo 1) */
	loff_t off_blk, off_state, off_oob, off_data, need_size;
	struct dentry *dbg_root, *dbg_dir;
	bool ready;
	u32 prng;
	u32 rprng;		/* separate stream for read effects */
	u32 cut_left;		/* ops until cut, 0 = disarmed */
	u32 cut_armed;		/* N of the current arming */
	u64 ops, programs, erases, page_reads, ebadmsg_pages, violations;
	u64 open_reads, partner_reads, weak_reads;
	bool shut_down;		/* _reboot ran: the chip takes no operation */
	u64 late_ops;		/* operations that arrived after that */
} sm;

static DECLARE_WAIT_QUEUE_HEAD(sm_never_wq);	/* nobody wakes it */

/* xorshift32: seeded, so that a campaign is reproducible from its seed. */
static u32 sm_xorshift(u32 *state)
{
	u32 x = *state;

	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	*state = x;
	return x;
}

/* Cut positions and erase damage. */
static u32 sm_rand(void)
{
	return sm_xorshift(&sm.prng);
}

/*
 * Read effects draw from their own stream, so that the number of reads does
 * not move the cut positions.
 */
static u32 sm_rand_read(void)
{
	return sm_xorshift(&sm.rprng);
}

/* ---- pairing ------------------------------------------------------------ */

/*
 * Both models are the distance-3 rule over units of 1 << sm.ushift pages
 * (see the top of this file). u is a unit index within a block, nu the
 * number of units per block.
 */
static bool d3_is_upper(u32 u, u32 nu)
{
	return u == nu - 1 || (u >= 2 && !(u & 1));
}

static u32 d3_partner(u32 u, u32 nu)
{
	if (u == 2)
		return 0;
	if (u == nu - 1)
		return nu - 3;
	return u - 3;
}

static u32 sm_units(void)
{
	return ppb >> sm.ushift;
}

/* Is page @pg (index within its block) an upper page? */
static bool sm_is_upper(u32 pg)
{
	return d3_is_upper(pg >> sm.ushift, sm_units());
}

/*
 * First page of the lower unit that shares its cells with upper page @pg
 * (dist3: the partner page; eo: the first page of the partner couple).
 */
static u32 sm_partner_unit(u32 pg)
{
	return d3_partner(pg >> sm.ushift, sm_units()) << sm.ushift;
}

/* The lower page that shares its cells with upper page @pg. */
static u32 sm_partner(u32 pg)
{
	return sm_partner_unit(pg) + (pg & ((1u << sm.ushift) - 1));
}

/*
 * The same pairing in the form the MTD core wants (mtd_pairing_scheme):
 * group 0 = lower pages, group 1 = upper pages, "pair" numbers the cell sets.
 * Pair q of the unit rule becomes pairs (q << ushift) + offset in the unit.
 */
static int sm_pair_get_info(struct mtd_info *mtd, int wunit,
			    struct mtd_pairing_info *info)
{
	u32 nu = sm_units(), u, q;

	if (wunit < 0 || wunit >= ppb)
		return -EINVAL;
	u = (u32)wunit >> sm.ushift;
	if (u == 0) {
		info->group = 0;
		q = 0;
	} else if (u == nu - 1) {
		info->group = 1;
		q = (nu - 2) / 2;
	} else if (u & 1) {
		info->group = 0;
		q = (u + 1) / 2;
	} else {
		info->group = 1;
		q = (u - 2) / 2;
	}
	info->pair = (q << sm.ushift) | (wunit & ((1u << sm.ushift) - 1));
	return 0;
}

static int sm_pair_get_wunit(struct mtd_info *mtd,
			     const struct mtd_pairing_info *info)
{
	u32 nu = sm_units(), q, u;

	if (info->pair < 0 || info->pair >= ppb / 2 ||
	    info->group < 0 || info->group > 1)
		return -EINVAL;
	q = (u32)info->pair >> sm.ushift;
	if (info->group == 0)
		u = q ? 2 * q - 1 : 0;
	else if (q == nu / 2 - 1)
		u = nu - 1;
	else
		u = 2 * q + 2;
	return (u << sm.ushift) | (info->pair & ((1u << sm.ushift) - 1));
}

static const struct mtd_pairing_scheme sm_pairing = {
	.ngroups = 2,
	.get_info = sm_pair_get_info,
	.get_wunit = sm_pair_get_wunit,
};

/* The upper page whose lower partner is page @pg, or ppb if @pg is upper. */
static u32 sm_upper_of(u32 pg)
{
	struct mtd_pairing_info info;

	if (sm_pair_get_info(NULL, pg, &info) || info.group)
		return ppb;
	info.group = 1;
	return sm_pair_get_wunit(NULL, &info);
}

/*
 * The table of the H27UCG8T2ATR-BC as measured, written page by page and
 * independent of the unit rule above; only used by the self-test.
 */
static bool eo_ref_is_upper(u32 pg)
{
	if (pg < 4)
		return false;
	if (pg >= ppb - 2)
		return true;
	return !(pg & 2);
}

static u32 eo_ref_partner(u32 pg)
{
	return (pg < 6 || pg >= ppb - 2) ? pg - 4 : pg - 6;
}

/* Load-time check that the descriptions of the pairing agree. */
static int sm_pairing_selftest(void)
{
	struct mtd_pairing_info info, lo;
	u32 pg, nlower = 0;

	for (pg = 0; pg < ppb; pg++) {
		if (sm_pair_get_info(NULL, pg, &info) ||
		    sm_pair_get_wunit(NULL, &info) != pg ||
		    info.group != (int)sm_is_upper(pg))
			goto bad;
		if (sm.model == SM_PAIR_EO &&
		    (eo_ref_is_upper(pg) != sm_is_upper(pg) ||
		     (sm_is_upper(pg) && eo_ref_partner(pg) != sm_partner(pg))))
			goto bad;
		if (info.group == 0) {
			nlower++;
			if (sm_upper_of(pg) >= ppb ||
			    sm_partner(sm_upper_of(pg)) != pg)
				goto bad;
			continue;
		}
		lo.pair = info.pair;
		lo.group = 0;
		if (sm_pair_get_wunit(NULL, &lo) != sm_partner(pg) ||
		    sm_partner(pg) >= pg || sm_is_upper(sm_partner(pg)))
			goto bad;
	}
	if (nlower != ppb / 2)
		goto bad;
	return 0;
bad:
	pr_err("pairing self-test failed at page %u\n", pg);
	return -EINVAL;
}

/* exported page index -> physical page index */
static u64 sm_phys(u64 lpage)
{
	struct mtd_pairing_info info = { .group = 0 };
	u32 lp, b;

	if (!slc_mode)
		return lpage;
	/* slc_mode exports the lower pages, in the order of their pairs */
	b = div_u64_rem(lpage, sm.lppb, &lp);
	info.pair = lp;
	return (u64)b * ppb + sm_pair_get_wunit(NULL, &info);
}

/*
 * eo read behaviour of the PROGRAMMED page @pg of block @b (top of file).
 * Called with sm_lock held.
 */
static enum sm_read_effect sm_read_effect(u32 b, u32 pg)
{
	u64 first = (u64)b * ppb;
	u32 up;

	if (sm.model != SM_PAIR_EO || slc_mode || (pg & 1))
		return RD_OK;
	if (sm_is_upper(pg)) {
		if (sm.state[first + pg + 1] != PS_PROGRAMMED)
			return RD_OPEN;
		if (sm.blk[b].last_prog == pg + 1 && weak_permille &&
		    sm_rand_read() % 1000 < weak_permille)
			return RD_WEAK;
		return RD_OK;
	}
	up = sm_upper_of(pg);
	if (up < ppb && sm.state[first + up] == PS_PROGRAMMED &&
	    sm.state[first + up + 1] != PS_PROGRAMMED)
		return RD_PARTNER;
	return RD_OK;
}

/* ---- OOB layout --------------------------------------------------------- */

static int sm_ooblayout_ecc(struct mtd_info *mtd, int section,
			    struct mtd_oob_region *r)
{
	if (section)
		return -ERANGE;
	r->offset = 2 + oobfree;
	r->length = oobsize - 2 - oobfree;
	return 0;
}

static int sm_ooblayout_free(struct mtd_info *mtd, int section,
			     struct mtd_oob_region *r)
{
	if (section)
		return -ERANGE;
	r->offset = 2;
	r->length = oobfree;
	return 0;
}

static const struct mtd_ooblayout_ops sm_ooblayout = {
	.ecc = sm_ooblayout_ecc,
	.free = sm_ooblayout_free,
};

/* ---- backing store I/O -------------------------------------------------- */

static int sm_pwrite(const void *buf, size_t len, loff_t pos)
{
	unsigned int flags = memalloc_noio_save();
	loff_t p = pos;
	ssize_t r = kernel_write(sm.f, buf, len, &p);

	memalloc_noio_restore(flags);
	if (r != len) {
		pr_err("backing write failed: pos %lld len %zu ret %zd\n",
		       pos, len, r);
		return r < 0 ? r : -EIO;
	}
	return 0;
}

static int sm_pread(void *buf, size_t len, loff_t pos)
{
	unsigned int flags = memalloc_noio_save();
	loff_t p = pos;
	ssize_t r = kernel_read(sm.f, buf, len, &p);

	memalloc_noio_restore(flags);
	if (r != len) {
		pr_err("backing read failed: pos %lld len %zu ret %zd\n",
		       pos, len, r);
		return r < 0 ? r : -EIO;
	}
	return 0;
}

static int sm_sync(void)
{
	unsigned int flags = memalloc_noio_save();
	int r = vfs_fsync(sm.f, 0);

	memalloc_noio_restore(flags);
	if (r)
		pr_err("backing fsync failed: %d\n", r);
	return r;
}

static int sm_put_hdr(void)
{
	return sm_pwrite(&sm.hdr, sizeof(sm.hdr), 0);
}

static int sm_put_blk(u32 b)
{
	return sm_pwrite(&sm.blk[b], sizeof(struct sm_blk),
			 sm.off_blk + (loff_t)b * sizeof(struct sm_blk));
}

static int sm_put_states(u64 first, u32 n)
{
	return sm_pwrite(&sm.state[first], n, sm.off_state + first);
}

static loff_t sm_data_pos(u64 page)
{
	return sm.off_data + (loff_t)page * writesize;
}

static loff_t sm_oob_pos(u64 page)
{
	return sm.off_oob + (loff_t)page * oobsize;
}

/* ---- rules, cut, damage ------------------------------------------------- */

/*
 * Take the device for one MTD operation, as nand_get_device() does: after
 * the shutdown for reboot the caller sleeps for ever.
 */
static void sm_get_device(const char *what)
{
	mutex_lock(&sm_lock);
	if (likely(!sm.shut_down))
		return;
	sm.late_ops++;
	pr_emerg("SIMMLC OPERATION AFTER SHUTDOWN: %s by %s (pid %d), #%llu; it blocks for ever, as on a raw NAND chip after nand_shutdown()\n",
		 what, current->comm, task_pid_nr(current), sm.late_ops);
	if (sm.late_ops <= 3)
		dump_stack();
	mutex_unlock(&sm_lock);
	for (;;)
		wait_event(sm_never_wq, false);
}

/*
 * mtd->_reboot, called by the MTD core's reboot notifier: wait for the
 * operation in flight, then take no further one (nand_shutdown()).
 */
static void sm_shutdown(struct mtd_info *mtd)
{
	mutex_lock(&sm_lock);
	if (!sm.shut_down) {
		sm.shut_down = true;
		sm_put_hdr();
		sm_sync();
		pr_info("SIMMLC SHUTDOWN: chip shut down for reboot after op #%llu (%llu programs, %llu erases); later operations block\n",
			sm.ops, sm.programs, sm.erases);
	}
	mutex_unlock(&sm_lock);
}

/* Report a broken NAND programming rule. Called with sm_lock held. */
static __printf(1, 2) void sm_violation(const char *fmt, ...)
{
	struct va_format vaf;
	va_list args;

	va_start(args, fmt);
	vaf.fmt = fmt;
	vaf.va = &args;
	pr_err("SIMMLC RULE VIOLATION: %pV\n", &vaf);
	va_end(args);
	sm.violations++;
	sm.hdr.violations++;
	if (sm.violations <= 5)
		dump_stack();
}

/* Arm the power cut at the @n-th counted operation from now (0 = disarm). */
static void sm_arm(u32 n, const char *how)
{
	sm.cut_left = n;
	sm.cut_armed = n;
	if (n)
		pr_info("power cut armed (%s): at op %u from now (op #%llu since load)\n",
			how, n, sm.ops + n);
	else
		pr_info("power cut disarmed\n");
}

/*
 * Account one program or erase operation and tell whether the armed power cut
 * falls on it. Operations whose kind is masked out by "cut_kind" are counted
 * in the statistics but do not advance the countdown. Called with sm_lock held.
 */
static bool sm_cut_due(unsigned int kind)
{
	sm.ops++;
	sm.hdr.total_ops++;
	if (!sm.cut_left || !(cut_kind & kind))
		return false;
	return --sm.cut_left == 0;
}

/* The power cut itself: persist what the damage model wrote, then reset. */
static void __noreturn sm_power_cut(void)
{
	sm.hdr.cuts++;
	sm_put_hdr();
	sm_sync();
	pr_emerg("SIMMLC POWER CUT: emergency_restart after op #%llu (armed %u), cuts so far %u\n",
		 sm.ops, sm.cut_armed, sm.hdr.cuts);
	emergency_restart();
	/* Not reached on QEMU virt (PSCI SYSTEM_RESET; -no-reboot exits). */
	panic("simmlc: emergency_restart() returned");
}

/* Mark page @pg of block @b DAMAGED, in memory and in the backing store. */
static void sm_damage(u32 b, u32 pg)
{
	u64 page = (u64)b * ppb + pg;

	sm.state[page] = PS_DAMAGED;
	sm_put_states(page, 1);
}

/*
 * Power cut during the program of page @pg of block @b. Nothing of the new
 * data is stored: the target page becomes DAMAGED, and for an upper page so
 * does its partner lower page (eo: the partner lower couple), which was
 * programmed (and possibly fsync'ed by the file system) earlier. This second
 * loss is what mlcguard has to repair. eo: the second page of a couple also
 * takes the first one with it (the other half of the same word line).
 * slc_mode is an ideal SLC: only the target page is damaged.
 */
static void __noreturn sm_cut_program(u32 b, u32 pg)
{
	struct sm_blk *bk = &sm.blk[b];
	u64 first = (u64)b * ppb;
	bool upper = !slc_mode && sm_is_upper(pg);
	bool half = !slc_mode && sm.model == SM_PAIR_EO && (pg & 1) &&
		    sm.state[first + pg - 1] == PS_PROGRAMMED;
	char extra[96] = "";
	u32 lp, i;

	sm_damage(b, pg);
	if (half) {
		sm_damage(b, pg - 1);
		snprintf(extra, sizeof(extra), ", %u (first half of the word line)",
			 pg - 1);
	}
	if (upper && sm.model == SM_PAIR_EO) {
		lp = sm_partner_unit(pg);
		for (i = 0; i < (1u << sm.ushift); i++)
			sm_damage(b, lp + i);
		pr_emerg("SIMMLC CUT DAMAGE: upper page program block %u page %u -> damaged pages %u (target)%s, %u and %u (partner lower couple)\n",
			 b, pg, pg, extra, lp, lp + 1);
	} else if (upper) {
		lp = sm_partner(pg);
		sm_damage(b, lp);
		pr_emerg("SIMMLC CUT DAMAGE: upper page program block %u page %u -> damaged pages %u (target) and %u (partner lower)\n",
			 b, pg, pg, lp);
	} else if (half) {
		pr_emerg("SIMMLC CUT DAMAGE: lower page program block %u page %u -> damaged pages %u (target) and %u (first half of the word line)\n",
			 b, pg, pg, pg - 1);
	} else {
		pr_emerg("SIMMLC CUT DAMAGE: lower page program block %u page %u -> damaged page %u\n",
			 b, pg, pg);
	}
	if (bk->last_prog == SM_NONE || pg > bk->last_prog)
		bk->last_prog = pg;
	sm_put_blk(b);
	sm_power_cut();
}

/*
 * Power cut during the erase of block @b: each page ends up ERASED or DAMAGED
 * (seeded PRNG, erase_damage_pct), and the block is flagged so that
 * programming it without a new, complete erase is reported as a violation.
 */
static void __noreturn sm_cut_erase(u32 b)
{
	u64 first = (u64)b * ppb;
	struct sm_blk *bk = &sm.blk[b];
	u32 pg, ndmg = 0;

	for (pg = 0; pg < ppb; pg++) {
		bool dmg = (sm_rand() % 100) < erase_damage_pct;

		sm.state[first + pg] = dmg ? PS_DAMAGED : PS_ERASED;
		ndmg += dmg;
	}
	bk->needs_erase = 1;
	bk->last_prog = SM_NONE;
	sm_put_states(first, ppb);
	sm_put_blk(b);
	pr_emerg("SIMMLC CUT DAMAGE: erase of block %u interrupted -> %u damaged, %u erased pages\n",
		 b, ndmg, ppb - ndmg);
	sm_power_cut();
}

/* ---- MTD ops ------------------------------------------------------------ */

/* Content of a DAMAGED page: reproducible pseudo-random bytes. */
static void sm_fill_garbage(u8 *buf, size_t len, u64 page)
{
	u32 x = (u32)page * 2654435761u + 0x9e3779b9u;
	size_t i;

	for (i = 0; i < len; i++) {
		x ^= x << 13;
		x ^= x >> 17;
		x ^= x << 5;
		buf[i] = x;
	}
}

static int sm_read_oob(struct mtd_info *mtd, loff_t from,
		       struct mtd_oob_ops *ops)
{
	size_t len = ops->datbuf ? ops->len : 0;
	size_t ooblen = ops->oobbuf ? ops->ooblen : 0;
	u32 oobunit = ops->mode == MTD_OPS_AUTO_OOB ? oobfree : oobsize;
	u32 oobbase = ops->mode == MTD_OPS_AUTO_OOB ? 2 : 0;
	u32 ooboffs = ops->ooboffs;
	u64 page = (u64)from >> ilog2(writesize);
	u32 col = from & (writesize - 1);
	bool failed = false;
	int ret = 0, max_flips = 0;

	ops->retlen = 0;
	ops->oobretlen = 0;

	sm_get_device("read");
	while (ops->retlen < len || ops->oobretlen < ooblen) {
		size_t dl = min_t(size_t, len - ops->retlen, writesize - col);
		size_t ol = min_t(size_t, ooblen - ops->oobretlen,
				  oobunit - ooboffs);
		enum sm_read_effect eff = RD_OK;
		u64 pp;
		u32 pg, b;
		u8 st;

		if (page >= sm.nr_lpages || ooboffs >= oobunit) {
			ret = -EINVAL;
			break;
		}
		pp = sm_phys(page);
		st = sm.state[pp];
		sm.page_reads++;
		if (st == PS_PROGRAMMED) {
			b = div_u64_rem(pp, ppb, &pg);
			eff = sm_read_effect(b, pg);
		}
		/* an open upper page reads like a damaged one */
		if (eff == RD_OPEN)
			st = PS_DAMAGED;

		if (dl) {
			u8 *dst = ops->datbuf + ops->retlen;

			if (st == PS_ERASED)
				memset(dst, 0xff, dl);
			else if (st == PS_PROGRAMMED)
				ret = sm_pread(dst, dl, sm_data_pos(pp) + col);
			else
				sm_fill_garbage(dst, dl, pp);
		}
		if (!ret && ol) {
			if (st == PS_ERASED)
				memset(sm.oobbuf, 0xff, oobsize);
			else if (st == PS_PROGRAMMED)
				ret = sm_pread(sm.oobbuf, oobsize, sm_oob_pos(pp));
			else
				sm_fill_garbage(sm.oobbuf, oobsize, ~pp);
			memcpy(ops->oobbuf + ops->oobretlen,
			       sm.oobbuf + oobbase + ooboffs, ol);
		}
		if (ret)
			break;
		if (st == PS_DAMAGED && ops->mode != MTD_OPS_RAW) {
			failed = true;
			mtd->ecc_stats.failed++;
			sm.ebadmsg_pages++;
			sm.open_reads += eff == RD_OPEN;
			if (ops->stats)
				ops->stats->uncorrectable_errors++;
		} else if ((eff == RD_PARTNER || eff == RD_WEAK) &&
			   ops->mode != MTD_OPS_RAW) {
			/* data intact, bitflips at the threshold: -EUCLEAN */
			max_flips = SM_FLIPS;
			mtd->ecc_stats.corrected += SM_FLIPS;
			if (eff == RD_PARTNER)
				sm.partner_reads++;
			else
				sm.weak_reads++;
			if (ops->stats)
				ops->stats->corrected_bitflips += SM_FLIPS;
		}
		ops->retlen += dl;
		ops->oobretlen += ol;
		col = 0;
		ooboffs = 0;
		page++;
	}
	mutex_unlock(&sm_lock);

	if (ret)
		return ret;
	/* like a NAND driver: the most bitflips of any page read */
	return failed ? -EBADMSG : max_flips;
}

/*
 * Program one physical page. @data may be NULL (OOB-only program), @oob is
 * the full raw oobsize area. Checks the programming rules, then either
 * injects the armed power cut or stores the page durably.
 * Called with sm_lock held.
 */
static int sm_program(u64 page, const u8 *data, const u8 *oob)
{
	u32 pg, b = div_u64_rem(page, ppb, &pg);
	struct sm_blk *bk = &sm.blk[b];
	int ret;

	if (bk->bad)
		sm_violation("program into bad block %u (page %u)", b, pg);
	if (bk->needs_erase)
		sm_violation("program into block %u page %u after an interrupted erase without re-erase",
			     b, pg);
	if (bk->last_prog != SM_NONE && pg <= bk->last_prog)
		sm_violation("non-ascending program in block %u: page %u after page %u",
			     b, pg, bk->last_prog);
	else if (sm.state[page] != PS_ERASED)
		sm_violation("program of non-erased page %u in block %u (state %#x)",
			     pg, b, sm.state[page]);

	sm.programs++;
	if (trace)
		pr_info("program block %u page %u (%s)%s\n", b, pg,
			sm_is_upper(pg) ? "upper" : "lower", data ? "" : " oob-only");
	if (sm_cut_due(sm_is_upper(pg) ? SM_OP_UPPER : SM_OP_LOWER))
		sm_cut_program(b, pg);

	if (data) {
		ret = sm_pwrite(data, writesize, sm_data_pos(page));
		if (ret)
			return ret;
	}
	ret = sm_pwrite(oob, oobsize, sm_oob_pos(page));
	if (ret)
		return ret;
	/*
	 * An OOB-only program leaves the data area 0xff; remember that by
	 * writing it, so later reads see the right content.
	 */
	if (!data) {
		u8 *ff = kmalloc(writesize, GFP_NOIO);

		if (!ff)
			return -ENOMEM;
		memset(ff, 0xff, writesize);
		ret = sm_pwrite(ff, writesize, sm_data_pos(page));
		kfree(ff);
		if (ret)
			return ret;
	}
	sm.state[page] = PS_PROGRAMMED;
	if (bk->last_prog == SM_NONE || pg > bk->last_prog)
		bk->last_prog = pg;
	ret = sm_put_states(page, 1);
	if (!ret)
		ret = sm_put_blk(b);
	if (!ret)
		ret = sm_sync();
	return ret;
}

static int sm_write_oob(struct mtd_info *mtd, loff_t to,
			struct mtd_oob_ops *ops)
{
	size_t len = ops->datbuf ? ops->len : 0;
	size_t ooblen = ops->oobbuf ? ops->ooblen : 0;
	u32 oobunit = ops->mode == MTD_OPS_AUTO_OOB ? oobfree : oobsize;
	u32 oobbase = ops->mode == MTD_OPS_AUTO_OOB ? 2 : 0;
	u32 ooboffs = ops->ooboffs;
	u64 page = (u64)to >> ilog2(writesize);
	int ret = 0;

	ops->retlen = 0;
	ops->oobretlen = 0;

	if ((to & (writesize - 1)) || (len & (writesize - 1))) {
		pr_warn("unaligned write: to %lld len %zu\n", to, len);
		return -EINVAL;
	}

	sm_get_device("program");
	while (ops->retlen < len || ops->oobretlen < ooblen) {
		size_t dl = min_t(size_t, len - ops->retlen, writesize);
		size_t ol = min_t(size_t, ooblen - ops->oobretlen,
				  oobunit - ooboffs);

		if (page >= sm.nr_lpages || ooboffs >= oobunit) {
			ret = -EINVAL;
			break;
		}
		memset(sm.oobbuf, 0xff, oobsize);
		if (ol)
			memcpy(sm.oobbuf + oobbase + ooboffs,
			       ops->oobbuf + ops->oobretlen, ol);
		ret = sm_program(sm_phys(page),
				 dl ? ops->datbuf + ops->retlen : NULL,
				 sm.oobbuf);
		if (ret)
			break;
		ops->retlen += dl;
		ops->oobretlen += ol;
		ooboffs = 0;
		page++;
	}
	mutex_unlock(&sm_lock);
	return ret;
}

static int sm_erase(struct mtd_info *mtd, struct erase_info *instr)
{
	u64 addr = instr->addr, end = instr->addr + instr->len;
	u32 ebsize = mtd->erasesize;
	int ret = 0;

	if ((addr & (ebsize - 1)) || (end & (ebsize - 1)) || end > mtd->size)
		return -EINVAL;

	sm_get_device("erase");
	for (; addr < end; addr += ebsize) {
		u32 b = div_u64(addr, ebsize);
		struct sm_blk *bk = &sm.blk[b];

		if (bk->bad) {
			instr->fail_addr = addr;
			ret = -EIO;
			break;
		}
		sm.erases++;
		if (trace)
			pr_info("erase block %u\n", b);
		if (sm_cut_due(SM_OP_ERASE))
			sm_cut_erase(b);

		memset(&sm.state[(u64)b * ppb], PS_ERASED, ppb);
		bk->last_prog = SM_NONE;
		bk->needs_erase = 0;
		bk->erase_count++;
		ret = sm_put_states((u64)b * ppb, ppb);
		if (!ret)
			ret = sm_put_blk(b);
		if (!ret)
			ret = sm_sync();
		if (ret) {
			instr->fail_addr = addr;
			break;
		}
	}
	mutex_unlock(&sm_lock);
	return ret;
}

static int sm_block_isbad(struct mtd_info *mtd, loff_t ofs)
{
	u32 b = div_u64(ofs, mtd->erasesize);
	int bad;

	if (b >= blocks)
		return -EINVAL;
	sm_get_device("block_isbad");
	bad = sm.blk[b].bad;
	mutex_unlock(&sm_lock);
	return bad ? 1 : 0;
}

static int sm_block_markbad(struct mtd_info *mtd, loff_t ofs)
{
	u32 b = div_u64(ofs, mtd->erasesize);
	int ret;

	if (b >= blocks)
		return -EINVAL;
	sm_get_device("block_markbad");
	pr_warn("block %u marked bad by upper layer\n", b);
	sm.blk[b].bad = 1;
	ret = sm_put_blk(b);
	if (!ret)
		ret = sm_sync();
	mutex_unlock(&sm_lock);
	return ret;
}

/* ---- runtime-writable cut params ---------------------------------------- */

static int sm_set_cut_after(const char *val, const struct kernel_param *kp)
{
	unsigned int n;
	int ret = kstrtouint(val, 0, &n);

	if (ret)
		return ret;
	mutex_lock(&sm_lock);
	cut_after = n;
	if (sm.ready)
		sm_arm(n, "cut_after");
	mutex_unlock(&sm_lock);
	return 0;
}

static int sm_set_cut_random(const char *val, const struct kernel_param *kp)
{
	unsigned int n;
	int ret = kstrtouint(val, 0, &n);

	if (ret)
		return ret;
	mutex_lock(&sm_lock);
	cut_random = n;
	if (sm.ready)
		sm_arm(n ? 1 + sm_rand() % n : 0, "cut_random");
	mutex_unlock(&sm_lock);
	return 0;
}

static const struct kernel_param_ops sm_cut_after_ops = {
	.set = sm_set_cut_after,
	.get = param_get_uint,
};

static const struct kernel_param_ops sm_cut_random_ops = {
	.set = sm_set_cut_random,
	.get = param_get_uint,
};

module_param_cb(cut_after, &sm_cut_after_ops, &cut_after, 0644);
MODULE_PARM_DESC(cut_after, "Arm a power cut at the N-th program/erase op from now (0 = off)");
module_param_cb(cut_random, &sm_cut_random_ops, &cut_random, 0644);
MODULE_PARM_DESC(cut_random, "Arm a power cut at a seeded-random op in [1, N] from now (0 = off)");

/* ---- debugfs ------------------------------------------------------------ */

/* Page index within its block of physical page @page (ppb is a power of 2). */
static u32 sm_page_in_block(u64 page)
{
	return (u32)page & (ppb - 1);
}

static int sm_stats_show(struct seq_file *s, void *unused)
{
	u64 i, damaged = 0, programmed = 0, open_couples = 0;
	u32 b, bad = 0, needs_erase = 0, max_ec = 0;

	mutex_lock(&sm_lock);
	for (i = 0; i < sm.nr_pages; i++) {
		u32 pg = sm_page_in_block(i);

		damaged += sm.state[i] == PS_DAMAGED;
		programmed += sm.state[i] == PS_PROGRAMMED;
		/* eo: first page of an upper couple whose second page is missing */
		if (sm.model == SM_PAIR_EO && !slc_mode && !(pg & 1) &&
		    sm_is_upper(pg) && sm.state[i] == PS_PROGRAMMED &&
		    sm.state[i + 1] != PS_PROGRAMMED)
			open_couples++;
	}
	for (b = 0; b < blocks; b++) {
		bad += sm.blk[b].bad;
		needs_erase += sm.blk[b].needs_erase;
		max_ec = max(max_ec, sm.blk[b].erase_count);
	}
	seq_printf(s, "name %s\nblocks %u\npages_per_block %u\nwritesize %u\noobsize %u\noobfree %u\n",
		   sm.mtd.name, blocks, ppb, writesize, oobsize, oobfree);
	seq_printf(s, "pairing %s\nweak_permille %u\n",
		   sm.model == SM_PAIR_EO ? "eo" : "dist3", weak_permille);
	seq_printf(s, "fresh %d\nloads %u\ncuts_total %u\nviolations_total %u\ntotal_ops %llu\n",
		   fresh, sm.hdr.loads, sm.hdr.cuts, sm.hdr.violations,
		   sm.hdr.total_ops);
	seq_printf(s, "ops %llu\nprograms %llu\nerases %llu\npage_reads %llu\nebadmsg_pages %llu\nviolations %llu\n",
		   sm.ops, sm.programs, sm.erases, sm.page_reads,
		   sm.ebadmsg_pages, sm.violations);
	seq_printf(s, "open_reads %llu\npartner_reads %llu\nweak_reads %llu\n",
		   sm.open_reads, sm.partner_reads, sm.weak_reads);
	seq_printf(s, "cut_armed %u\ncut_left %u\ncut_kind %u\n",
		   sm.cut_armed, sm.cut_left, cut_kind);
	seq_printf(s, "shutdown_hook %d\nshut_down %d\nlate_ops %llu\n",
		   shutdown ? 1 : 0, sm.shut_down ? 1 : 0, sm.late_ops);
	seq_printf(s, "pages_programmed %llu\npages_damaged %llu\nopen_upper_couples %llu\nblocks_bad %u\nblocks_needs_erase %u\nmax_erase_count %u\n",
		   programmed, damaged, open_couples, bad, needs_erase, max_ec);
	mutex_unlock(&sm_lock);
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(sm_stats);

/* ---- init / exit -------------------------------------------------------- */

static int sm_check_params(void)
{
	if (!is_power_of_2(ppb) || ppb < 8 || ppb > 1024 ||
	    !is_power_of_2(writesize) || writesize < 512 || writesize > 65536 ||
	    oobfree < 1 || oobsize < oobfree + 3 || oobsize > 4096 ||
	    blocks < 4 || blocks > 65536 || erase_damage_pct > 100) {
		pr_err("invalid geometry parameters\n");
		return -EINVAL;
	}
	if (slc_mode && slc_part) {
		pr_err("slc_mode and slc_part are mutually exclusive\n");
		return -EINVAL;
	}
	if (sysfs_streq(pairing, "eo")) {
		sm.model = SM_PAIR_EO;
		sm.ushift = 1;
	} else if (sysfs_streq(pairing, "dist3")) {
		sm.model = SM_PAIR_DIST3;
		sm.ushift = 0;
	} else {
		pr_err("pairing=%s: expected eo or dist3\n", pairing);
		return -EINVAL;
	}
	/* the unit rule needs at least 8 units per block */
	if ((ppb >> sm.ushift) < 8 || weak_permille > 1000) {
		pr_err("pairing %s needs at least %u pages per block; weak_permille <= 1000\n",
		       pairing, 8u << sm.ushift);
		return -EINVAL;
	}
	return 0;
}

static int sm_load_or_format(void)
{
	loff_t size = i_size_read(sm.f->f_mapping->host);
	u64 i;
	int ret;

	sm.nr_pages = (u64)blocks * ppb;
	sm.lppb = slc_mode ? ppb / 2 : ppb;
	sm.nr_lpages = (u64)blocks * sm.lppb;
	sm.off_blk = 4096;
	sm.off_state = round_up(sm.off_blk + (loff_t)blocks * sizeof(struct sm_blk), 4096);
	sm.off_oob = round_up(sm.off_state + (loff_t)sm.nr_pages, 4096);
	sm.off_data = round_up(sm.off_oob + (loff_t)sm.nr_pages * oobsize, SZ_1M);
	sm.need_size = sm.off_data + (loff_t)sm.nr_pages * writesize;
	if (size < sm.need_size) {
		pr_err("backing %s too small: %lld bytes, need %lld\n",
		       disk, size, sm.need_size);
		return -ENOSPC;
	}

	ret = sm_pread(&sm.hdr, sizeof(sm.hdr), 0);
	if (ret)
		return ret;

	if (!reformat && !memcmp(sm.hdr.magic, SM_MAGIC, 8)) {
		if (sm.hdr.version != SM_VERSION || sm.hdr.blocks != blocks ||
		    sm.hdr.ppb != ppb || sm.hdr.writesize != writesize ||
		    sm.hdr.oobsize != oobsize || sm.hdr.oobfree != oobfree ||
		    sm.hdr.slc_mode != slc_mode || sm.hdr.pairing != sm.model) {
			pr_err("backing store geometry/version/mode mismatch (v%u %ux%ux%u+%u/%u slc_mode=%u pairing=%u); use reformat=1\n",
			       sm.hdr.version, sm.hdr.blocks, sm.hdr.ppb,
			       sm.hdr.writesize, sm.hdr.oobsize, sm.hdr.oobfree,
			       sm.hdr.slc_mode, sm.hdr.pairing);
			return -EINVAL;
		}
		ret = sm_pread(sm.blk, blocks * sizeof(struct sm_blk), sm.off_blk);
		if (!ret)
			ret = sm_pread(sm.state, sm.nr_pages, sm.off_state);
		if (ret)
			return ret;
		for (i = 0; i < sm.nr_pages; i++) {
			u8 st = sm.state[i];

			if (st != PS_ERASED && st != PS_PROGRAMMED && st != PS_DAMAGED) {
				pr_err("corrupt page state %#x at page %llu\n", st, i);
				return -EUCLEAN;
			}
		}
		fresh = 0;
	} else {
		memset(&sm.hdr, 0, sizeof(sm.hdr));
		memcpy(sm.hdr.magic, SM_MAGIC, 8);
		sm.hdr.version = SM_VERSION;
		sm.hdr.blocks = blocks;
		sm.hdr.ppb = ppb;
		sm.hdr.writesize = writesize;
		sm.hdr.oobsize = oobsize;
		sm.hdr.oobfree = oobfree;
		sm.hdr.slc_mode = slc_mode;
		sm.hdr.pairing = sm.model;
		memset(sm.state, PS_ERASED, sm.nr_pages);
		for (i = 0; i < blocks; i++) {
			memset(&sm.blk[i], 0, sizeof(struct sm_blk));
			sm.blk[i].last_prog = SM_NONE;
		}
		ret = sm_pwrite(sm.blk, blocks * sizeof(struct sm_blk), sm.off_blk);
		if (!ret)
			ret = sm_pwrite(sm.state, sm.nr_pages, sm.off_state);
		if (ret)
			return ret;
		fresh = 1;
		pr_info("formatted new backing store on %s (%lld bytes used)\n",
			disk, sm.need_size);
	}
	sm.hdr.loads++;
	ret = sm_put_hdr();
	if (!ret)
		ret = sm_sync();
	return ret;
}

static void sm_free(void)
{
	vfree(sm.state);
	vfree(sm.blk);
	kfree(sm.oobbuf);
	if (!IS_ERR_OR_NULL(sm.f))
		filp_close(sm.f, NULL);
}

static int __init simmlc_init(void)
{
	static const char * const no_parsers[] = { NULL };
	struct mtd_info *mtd = &sm.mtd;
	int ret;

	ret = sm_check_params();
	if (ret)
		return ret;
	ret = sm_pairing_selftest();
	if (ret)
		return ret;

	sm.prng = seed ? seed : get_random_u32();
	if (!sm.prng)
		sm.prng = 0x2545f491;
	sm.rprng = sm.prng ^ 0x5bd1e995;
	if (!sm.rprng)
		sm.rprng = 0x2545f491;

	sm.f = filp_open(disk, O_RDWR | O_LARGEFILE, 0);
	if (IS_ERR(sm.f)) {
		ret = PTR_ERR(sm.f);
		pr_err("cannot open backing store %s: %d\n", disk, ret);
		sm.f = NULL;
		return ret;
	}
	sm.state = vmalloc((size_t)blocks * ppb);
	sm.blk = vzalloc(blocks * sizeof(struct sm_blk));
	sm.oobbuf = kmalloc(oobsize, GFP_KERNEL);
	if (!sm.state || !sm.blk || !sm.oobbuf) {
		ret = -ENOMEM;
		goto err;
	}

	mutex_lock(&sm_lock);
	ret = sm_load_or_format();
	mutex_unlock(&sm_lock);
	if (ret)
		goto err;

	if (slc_mode || slc_part)
		snprintf(sm.partname, sizeof(sm.partname), "%s-slc", name);
	mtd->name = slc_mode ? sm.partname : name;
	mtd->type = slc_mode ? MTD_NANDFLASH : MTD_MLCNANDFLASH;
	mtd->flags = MTD_CAP_NANDFLASH;
	mtd->size = (u64)blocks * sm.lppb * writesize;
	mtd->erasesize = sm.lppb * writesize;
	mtd->writesize = writesize;
	mtd->writebufsize = writesize;
	mtd->oobsize = oobsize;
	mtd->oobavail = oobfree;
	mtd->subpage_sft = 0;
	mtd->ecc_strength = 40;
	mtd->ecc_step_size = 1024;
	mtd->bitflip_threshold = SM_THRESHOLD;
	mtd->owner = THIS_MODULE;
	mtd->_erase = sm_erase;
	mtd->_read_oob = sm_read_oob;
	mtd->_write_oob = sm_write_oob;
	mtd->_block_isbad = sm_block_isbad;
	mtd->_block_markbad = sm_block_markbad;
	if (shutdown)
		mtd->_reboot = sm_shutdown;
	mtd_set_ooblayout(mtd, &sm_ooblayout);
	if (!slc_mode)
		mtd_set_pairing_scheme(mtd, &sm_pairing);

	if (slc_part) {
		sm.part.name = sm.partname;
		sm.part.offset = 0;
		sm.part.size = MTDPART_SIZ_FULL;
		sm.part.add_flags = MTD_SLC_ON_MLC_EMULATION;
		ret = mtd_device_parse_register(mtd, no_parsers, NULL, &sm.part, 1);
	} else {
		ret = mtd_device_parse_register(mtd, no_parsers, NULL, NULL, 0);
	}
	if (ret) {
		pr_err("mtd registration failed: %d\n", ret);
		goto err;
	}

	sm.dbg_root = debugfs_create_dir("simmlc", NULL);
	sm.dbg_dir = debugfs_create_dir(name, sm.dbg_root);
	debugfs_create_file("stats", 0444, sm.dbg_dir, NULL, &sm_stats_fops);

	mutex_lock(&sm_lock);
	sm.ready = true;
	if (cut_after)
		sm_arm(cut_after, "cut_after at load");
	else if (cut_random)
		sm_arm(1 + sm_rand() % cut_random, "cut_random at load");
	mutex_unlock(&sm_lock);

	pr_info("MTD '%s'%s: MLC %u blocks x %u pages x %u+%u bytes (%llu MiB exported), oobfree %u, pairing %s, backing %s, fresh %d, load #%u, cuts so far %u, seed %u\n",
		name, slc_part ? " (exported as mtdcore SLC-emulation partition '-slc')" :
		slc_mode ? " (exported as SLC NAND '-slc', lower pages only)" : "",
		blocks, ppb, writesize, oobsize, mtd->size >> 20, oobfree,
		sm.model == SM_PAIR_EO ? "eo (H27UCG8T2ATR-BC couples)" : "dist3",
		disk, fresh, sm.hdr.loads, sm.hdr.cuts, seed);
	return 0;

err:
	sm_free();
	return ret;
}

static void __exit simmlc_exit(void)
{
	mtd_device_unregister(&sm.mtd);
	debugfs_remove_recursive(sm.dbg_root);
	mutex_lock(&sm_lock);
	sm.ready = false;
	sm_put_hdr();
	sm_sync();
	mutex_unlock(&sm_lock);
	sm_free();
}

module_init(simmlc_init);
module_exit(simmlc_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("TEST ONLY: persistent MLC NAND simulator with power-cut injection");
MODULE_AUTHOR("Vicy-DE");
