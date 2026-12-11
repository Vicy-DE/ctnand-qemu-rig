# SPDX-License-Identifier: GPL-2.0-or-later
# Stand-alone out-of-tree build: make KDIR=<kernel build dir> ARCH=arm CROSS_COMPILE=...
# The rig builds this module through ../build-modules.sh instead.
KDIR ?= /lib/modules/$(shell uname -r)/build

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean

.PHONY: all clean
