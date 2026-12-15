#!/usr/bin/env bash
# Resolve "latest" to concrete versions.
#   resolve-versions.sh <openwrt_version|latest> <headscale_version|latest>
# Prints shell assignments: OPENWRT_VERSION=... HEADSCALE_VERSION=...
# headscale "latest" is the newest stable release of $HEADSCALE_SERIES (lib.sh);
# an explicit version must belong to that series too.
. "$(dirname "$0")/lib.sh"

owrt="${1:-latest}"
hs="${2:-latest}"

if [ "$owrt" = latest ]; then
	owrt="$(curl -fsSL --retry 5 --proto '=https' "$OPENWRT_DL/.versions.json" | json_get 'd["stable_version"]')"
fi
[[ "$owrt" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$ ]] || die "invalid OpenWrt version '$owrt'"

if [ "$hs" = latest ]; then
	hs="$(github_api "repos/$HEADSCALE_REPO/releases?per_page=100" | python3 -I -c '
import json, re, sys
series = sys.argv[1]
best = None
for r in json.load(sys.stdin):
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", r["tag_name"])
    if r["draft"] or r["prerelease"] or not m or f"{m[1]}.{m[2]}" != series:
        continue
    v = tuple(map(int, m.groups()))
    best = max(best or v, v)
print(".".join(map(str, best)) if best else "")
' "$HEADSCALE_SERIES")"
	[ -n "$hs" ] || die "no stable headscale $HEADSCALE_SERIES.x release found"
fi
hs="${hs#v}"
[[ "$hs" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]] || die "invalid headscale version '$hs'"
[[ "$hs" == "$HEADSCALE_SERIES".* ]] \
	|| die "headscale $hs is not in the supported series $HEADSCALE_SERIES.x (set HEADSCALE_SERIES to override)"

echo "OPENWRT_VERSION=$owrt"
echo "HEADSCALE_VERSION=$hs"
