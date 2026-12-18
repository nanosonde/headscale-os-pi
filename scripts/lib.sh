# shellcheck shell=bash
# Common helpers for the headscale-os-pi build scripts.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENWRT_DL="${OPENWRT_DL:-https://downloads.openwrt.org}"
HEADSCALE_REPO="${HEADSCALE_REPO:-juanfont/headscale}"
# headscale release series headscale-os-pi supports: "latest" stays within it, as the
# next series changes the config, CLI and database in ways the appliance must follow.
HEADSCALE_SERIES="${HEADSCALE_SERIES:-0.30}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

fetch() {
	# fetch <url> <outfile>
	curl -fsSL --retry 5 --retry-delay 3 --proto '=https' --tlsv1.2 -o "$2" "$1"
}

github_api() {
	local auth=()
	[ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
	curl -fsSL --retry 5 --retry-delay 3 --proto '=https' \
		-H 'Accept: application/vnd.github+json' "${auth[@]}" "https://api.github.com/$1"
}

json_get() {
	# json_get <python expression on variable d>   (reads JSON from stdin)
	python3 -I -c "import json,sys; d=json.load(sys.stdin); print($1)"
}

load_target() {
	local t="$1" f="$REPO_ROOT/config/targets/$1.env"
	[ -f "$f" ] || die "unknown target '$t' (available: $(cd "$REPO_ROOT/config/targets" && ls ./*.env | sed 's|./||; s|\.env||' | tr '\n' ' '))"
	# shellcheck disable=SC1090
	. "$f"
	TARGET="$t"
	IB_TARGET_DASH="${IB_TARGET//\//-}"
}
