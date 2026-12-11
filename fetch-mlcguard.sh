#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Make the sources of the module under test (mlcguard) available.
#
# Usage: ./fetch-mlcguard.sh [-h]
#
# Source selection (see config.sh):
#   1. MLCGUARD_SRC=<dir> in the environment: used as is
#   2. ../mlcguard next to this checkout:     used as is
#   3. otherwise the pinned commit MLCGUARD_COMMIT of MLCGUARD_REPO is
#      fetched into dl/mlcguard-<commit>; the checked-out commit id is
#      verified, so the pin is as strong as a hash check.
set -euo pipefail
. "$(dirname "$0")/config.sh"

case ${1:-} in
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac

if [ "$MLCGUARD_ORIGIN" != pinned ]; then
	[ -f "$MLCGUARD_SRC/Kbuild" ] || die "no Kbuild in $MLCGUARD_SRC (mlcguard source: $MLCGUARD_ORIGIN)"
	echo "ok     mlcguard  $MLCGUARD_ORIGIN checkout $MLCGUARD_SRC"
	exit 0
fi

need_tools git
head_of() { git -C "$1" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null || true; }

if [ "$(head_of "$MLCGUARD_CACHE")" != "$MLCGUARD_COMMIT" ]; then
	echo "fetch  mlcguard  $MLCGUARD_REPO @ ${MLCGUARD_COMMIT:0:12}"
	tmp=$MLCGUARD_CACHE.part
	rm -rf "$tmp" "$MLCGUARD_CACHE"
	mkdir -p "$tmp"
	git -C "$tmp" init -q
	git -C "$tmp" fetch -q --depth 1 "$MLCGUARD_REPO" "$MLCGUARD_COMMIT" ||
		die "cannot fetch commit $MLCGUARD_COMMIT from $MLCGUARD_REPO (MLCGUARD_COMMIT must be a full commit id)"
	git -C "$tmp" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
	[ "$(head_of "$tmp")" = "$MLCGUARD_COMMIT" ] || die "fetched commit is not $MLCGUARD_COMMIT"
	mv "$tmp" "$MLCGUARD_CACHE"
fi
[ -f "$MLCGUARD_CACHE/Kbuild" ] || die "no Kbuild in $MLCGUARD_CACHE"
echo "ok     mlcguard  pinned commit ${MLCGUARD_COMMIT:0:12}"
