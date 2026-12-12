# SPDX-License-Identifier: GPL-2.0-or-later
#
# Entry point of the ctnand QEMU power-cut rig. "make help" lists the targets.
# The work is done by the shell scripts next to this file; each has -h.

N       ?= 20
SEED    ?= 1
CUTMAX  ?= 1500
MODE    ?= guard
# simmlc pairing model: eo (the H27UCG8T2ATR-BC as measured) or dist3 (old)
PAIRING ?= eo
# mlcguard unit_pages; empty = the one matching PAIRING (eo 2, dist3 1)
UNIT    ?=
# extra kernel arguments for the guest, e.g. ARGS="rig.cutkind=4"
ARGS    ?=
# campaign output directory; default runs/<mode>-<timestamp>
OUTDIR  ?=
# checkpatch.pl of a kernel tree, for "make check" (optional)
CHECKPATCH ?=

IMAGES   := out/initrd.img out/vmlinuz
SCRIPTS  := $(wildcard *.sh) tools/bench-boot.sh
CAMPAIGN  = ./run-campaign.sh -n $(N) -s $(SEED) -c $(CUTMAX) -p $(PAIRING) $(if $(UNIT),-u $(UNIT)) $(if $(OUTDIR),-o $(OUTDIR))

.PHONY: all help fetch build campaign nocut reboot control baseline once check clean distclean

all: ## fetch the pinned inputs and build everything (the default)
	./build-all.sh

help: ## show this list
	@awk -F ':.*## ' '/^[a-z-]+:.*## /{printf "  make %-10s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo "Variables: N=$(N) SEED=$(SEED) CUTMAX=$(CUTMAX) MODE=$(MODE) PAIRING=$(PAIRING) UNIT=$(UNIT) OUTDIR= ARGS="

fetch: ## only download: Debian packages (sha256-pinned) and mlcguard
	./fetch-debs.sh
	./fetch-mlcguard.sh

build: ## rebuild the modules and the initramfs (after source changes)
	./build-kdir.sh
	./build-modules.sh -w W=1
	./build-initramfs.sh

$(IMAGES):
	./build-all.sh

campaign: $(IMAGES) ## N boots with power cuts; MODE=guard must pass every boot
	$(CAMPAIGN) -m $(MODE) $(if $(ARGS),-- $(ARGS))

nocut: $(IMAGES) ## N boots without power cuts (regression); MODE=guard must pass every boot
	$(CAMPAIGN) -N -m $(MODE) $(if $(ARGS),-- $(ARGS))

reboot: $(IMAGES) ## N boots that end with an orderly reboot or power-off, UBIFS mounted; none may hang
	$(CAMPAIGN) -E mixed -t 180 -m $(MODE) $(if $(ARGS),-- $(ARGS))

control: $(IMAGES) ## the same without protection (passthrough); succeeds if it FAILS to verify
	$(CAMPAIGN) -m passthrough -x $(if $(ARGS),-- $(ARGS))

baseline: $(IMAGES) ## the same on ideal SLC without mlcguard; validates the rig itself
	$(CAMPAIGN) -m slcemu $(if $(ARGS),-- $(ARGS))

once: $(IMAGES) ## one interactive boot on a fresh disk, no cut (Ctrl-A x quits)
	./run-once.sh -f -N -m $(MODE) -p $(PAIRING) $(if $(ARGS),-- $(ARGS))

check: ## static checks: shell syntax, shellcheck and checkpatch where available
	@for f in $(SCRIPTS) config.sh; do bash -n $$f || exit 1; done; echo "bash -n: ok"
	@sh -n initramfs/init && echo "sh -n initramfs/init: ok"
	@python3 -I -m py_compile tools/modcheck.py && echo "py_compile tools/modcheck.py: ok"
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -x $(SCRIPTS) && shellcheck -s dash initramfs/init && echo "shellcheck: ok"; \
	else echo "shellcheck: not installed, skipped"; fi
	@if [ -n "$(CHECKPATCH)" ]; then \
		perl $(CHECKPATCH) --no-tree -f simmlc/simmlc.c; \
	else echo "checkpatch: set CHECKPATCH=<linux>/scripts/checkpatch.pl to run it"; fi

clean: ## remove build products (keeps downloads and campaign results)
	rm -rf build out kdir

distclean: clean ## also remove the downloads and all campaign runs
	rm -rf dl runs
