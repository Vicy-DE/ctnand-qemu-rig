#!/bin/bash
# Download the pinned Debian packages (deb.debian.org only), verify sha256 and
# extract each with dpkg-deb -x into dl/<name>/x. No maintainer scripts are run.
set -euo pipefail
. "$(dirname "$0")/config.sh"

M=https://deb.debian.org/debian/pool/main
S=https://deb.debian.org/debian-security/pool/updates/main

# name | url | sha256 (from the trixie / trixie-security Packages indexes)
PKGS="
linux-image-armmp|$S/l/linux/linux-image-${KVER}_${DEBVER}_armhf.deb|ba7f30e021f7ca3c37a73e9208e749ddd90dc80497cecc17877720b5910a08fa
linux-headers-armmp|$S/l/linux/linux-headers-${KVER}_${DEBVER}_armhf.deb|0f69ee03d2da858849bb5166504bcb7e08b05b23deb42f97d3e6da173d429ba1
linux-headers-common|$S/l/linux/linux-headers-${KABI}-common_${DEBVER}_all.deb|3f7909c2ffd51ea112751eebb95d730f5dbb645c412b92f3fe0b52dfe205c19d
linux-kbuild-amd64|$S/l/linux/linux-kbuild-${KABI}_${DEBVER}_amd64.deb|33c160b8e14523aa4e87badf4e612a9da93cd79ea8c30e72613e37ff82a269a1
busybox-static-armhf|$M/b/busybox/busybox-static_1.37.0-6+b9_armhf.deb|8b35210e08d559ecc0ddb660dd96f6f9694f69eb27f1dc608f5eeda56d94509e
mtd-utils-armhf|$M/m/mtd-utils/mtd-utils_2.3.0-1_armhf.deb|133608a767419805308915d2ff1fce3c498aef7d6c485f86b506e19c581a395e
libc6-armhf|$S/g/glibc/libc6_2.41-12+deb13u6_armhf.deb|9ee31e08c0f49c731883c22ea9ae94019bae6a751114afd66a2facbf50e6f6b6
coreutils-armhf|$M/c/coreutils/coreutils_9.7-3_armhf.deb|6df222dd53265e43122806fe23194f0c75ef2367ca63fb40b3e1853285675f46
"

for line in $PKGS; do
	IFS='|' read -r name url sha <<<"$line"
	dir=$DL/$name
	deb=$dir/$(basename "$url")
	mkdir -p "$dir"
	if [ ! -f "$deb" ] || ! echo "$sha  $deb" | sha256sum -c --quiet 2>/dev/null; then
		echo "fetch  $name"
		curl -sSf -o "$deb.part" "$url"
		mv "$deb.part" "$deb"
	fi
	echo "$sha  $deb" | sha256sum -c --quiet
	if [ ! -d "$dir/x" ]; then
		mkdir "$dir/x.part"
		dpkg-deb -x "$deb" "$dir/x.part"
		mv "$dir/x.part" "$dir/x"
	fi
	echo "ok     $name  $(basename "$deb")"
done
