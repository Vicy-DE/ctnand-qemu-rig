#!/bin/bash
# Fetch (if needed) + assemble KDIR + build modules + build initramfs.
set -euo pipefail
cd "$(dirname "$0")"
./fetch-debs.sh
[ -f kdir/usr/src/linux-headers-6.12.121+deb13-armmp/Makefile ] || ./build-kdir.sh
./build-modules.sh
./build-initramfs.sh
