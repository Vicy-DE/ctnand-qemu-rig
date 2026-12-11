#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Download the pinned Debian packages, verify their sha256 and extract each
# with "dpkg-deb -x" into dl/<name>/x. Nothing is installed on the host and no
# maintainer script is run. Already verified downloads are not fetched again.
#
# Usage: ./fetch-debs.sh [-h]
#
# The eight packages are about 76 MB in total, most of it the kernel image.
# Each package is tried on deb.debian.org first and then on
# snapshot.debian.org, which keeps every version forever. The second source
# matters because debian-security drops a kernel version from its pool as
# soon as the next one is published. Either way the sha256 below decides.
# How to move the pins to a newer kernel: README.md, "Updating the pins".
set -euo pipefail
. "$(dirname "$0")/config.sh"

case ${1:-} in
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac
need_tools curl sha256sum dpkg-deb

# Any snapshot.debian.org timestamp at or after the publication of every pin.
SNAPSHOT=20261210T000000Z

# archive key -> pool on the live mirror, pool on the snapshot service
pool_live() {
	case $1 in
	main) echo "https://deb.debian.org/debian/pool/main" ;;
	security) echo "https://deb.debian.org/debian-security/pool/updates/main" ;;
	esac
}
pool_snapshot() {
	case $1 in
	main) echo "https://snapshot.debian.org/archive/debian/$SNAPSHOT/pool/main" ;;
	security) echo "https://snapshot.debian.org/archive/debian-security/$SNAPSHOT/pool/updates/main" ;;
	esac
}

# name | archive | path below the pool | sha256 (from the Packages index)
PKGS="
linux-image-armmp|security|l/linux/linux-image-${KVER}_${DEBVER}_armhf.deb|ba7f30e021f7ca3c37a73e9208e749ddd90dc80497cecc17877720b5910a08fa
linux-headers-armmp|security|l/linux/linux-headers-${KVER}_${DEBVER}_armhf.deb|0f69ee03d2da858849bb5166504bcb7e08b05b23deb42f97d3e6da173d429ba1
linux-headers-common|security|l/linux/linux-headers-${KABI}-common_${DEBVER}_all.deb|3f7909c2ffd51ea112751eebb95d730f5dbb645c412b92f3fe0b52dfe205c19d
linux-kbuild-amd64|security|l/linux/linux-kbuild-${KABI}_${DEBVER}_amd64.deb|33c160b8e14523aa4e87badf4e612a9da93cd79ea8c30e72613e37ff82a269a1
busybox-static-armhf|main|b/busybox/busybox-static_1.37.0-6+b9_armhf.deb|8b35210e08d559ecc0ddb660dd96f6f9694f69eb27f1dc608f5eeda56d94509e
mtd-utils-armhf|main|m/mtd-utils/mtd-utils_2.3.0-1_armhf.deb|133608a767419805308915d2ff1fce3c498aef7d6c485f86b506e19c581a395e
libc6-armhf|security|g/glibc/libc6_2.41-12+deb13u6_armhf.deb|9ee31e08c0f49c731883c22ea9ae94019bae6a751114afd66a2facbf50e6f6b6
coreutils-armhf|main|c/coreutils/coreutils_9.7-3_armhf.deb|6df222dd53265e43122806fe23194f0c75ef2367ca63fb40b3e1853285675f46
"

sha_ok() { # file sha256
	[ -f "$1" ] && echo "$2  $1" | sha256sum -c --quiet >/dev/null 2>&1
}

# Progress bar on a terminal, silence in logs; give up on a stalled transfer.
CURL_PROGRESS=-s
[ -t 2 ] && CURL_PROGRESS=--progress-bar

download() { # url file
	curl -fL "$CURL_PROGRESS" --retry 2 --connect-timeout 30 \
		--speed-limit 1024 --speed-time 60 -o "$2.part" "$1"
}

for line in $PKGS; do
	IFS='|' read -r name archive path sha <<<"$line"
	dir=$DL/$name
	deb=$dir/${path##*/}
	mkdir -p "$dir"
	if ! sha_ok "$deb" "$sha"; then
		got=
		for url in "$(pool_live "$archive")/$path" "$(pool_snapshot "$archive")/$path"; do
			echo "fetch  $name  ${url%%/pool/*}"
			if ! download "$url" "$deb"; then
				echo "       not available there"
			elif ! sha_ok "$deb.part" "$sha"; then
				echo "       sha256 mismatch (file discarded)"
			else
				mv "$deb.part" "$deb"
				got=1
				break
			fi
			rm -f "$deb.part"
		done
		[ -n "$got" ] || die "cannot fetch ${path##*/} with sha256 $sha from any source"
		rm -rf "$dir/x" # never keep an extraction of a different file
	fi
	if [ ! -d "$dir/x" ]; then
		rm -rf "$dir/x.part"
		mkdir "$dir/x.part"
		dpkg-deb -x "$deb" "$dir/x.part"
		mv "$dir/x.part" "$dir/x"
	fi
	echo "ok     $name  ${deb##*/}"
done
