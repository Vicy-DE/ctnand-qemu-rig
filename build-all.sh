#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Everything from an empty checkout to a bootable rig: fetch the pinned
# packages and mlcguard, assemble the KDIR, build the modules (W=1, warnings
# are failures) and the initramfs. Safe to re-run; downloads and the KDIR are
# reused. "make" does the same.
#
# Usage: ./build-all.sh [-h]
set -euo pipefail
cd "$(dirname "$0")"
. ./config.sh

case ${1:-} in
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac

./fetch-debs.sh
./fetch-mlcguard.sh
./build-kdir.sh
./build-modules.sh -w W=1
./build-initramfs.sh
