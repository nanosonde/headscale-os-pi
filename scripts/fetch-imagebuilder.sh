#!/usr/bin/env bash
# Download and verify the official OpenWrt Image Builder.
#   fetch-imagebuilder.sh <openwrt_version> <ib_target e.g. x86/64> <cache_dir>
# Verification chain: sha256sums is GPG-signed by the OpenWrt release key
# (pinned in config/keys/), the tarball must match sha256sums.
# Prints the path of the verified tarball.
. "$(dirname "$0")/lib.sh"

ver="$1"; ib_target="$2"; cache="$3"
base="$OPENWRT_DL/releases/$ver/targets/$ib_target"
dir="$cache/openwrt-$ver-${ib_target//\//-}"
mkdir -p "$dir"

log "Fetching sha256sums for OpenWrt $ver $ib_target"
fetch "$base/sha256sums" "$dir/sha256sums"
fetch "$base/sha256sums.asc" "$dir/sha256sums.asc"

gnupg="$(mktemp -d)"
trap 'rm -rf "$gnupg"' EXIT
cat "$REPO_ROOT"/config/keys/*.asc | gpg --homedir "$gnupg" --batch --quiet --dearmor > "$gnupg/openwrt.gpg"
gpgv --keyring "$gnupg/openwrt.gpg" "$dir/sha256sums.asc" "$dir/sha256sums" >&2 \
	|| die "GPG signature of sha256sums is INVALID (or signed by a key not in config/keys/)"
log "sha256sums signature OK"

line="$(grep -E ' \*?openwrt-imagebuilder-[^ ]+\.Linux-x86_64\.tar\.(zst|xz)$' "$dir/sha256sums" | head -n1)"
[ -n "$line" ] || die "no Image Builder listed in sha256sums"
file="${line##* }"; file="${file#\*}"

if [ -f "$dir/$file" ] && (cd "$dir" && echo "$line" | sha256sum -c --status -); then
	log "Using cached $file"
else
	log "Downloading $file"
	fetch "$base/$file" "$dir/$file.part"
	mv "$dir/$file.part" "$dir/$file"
	(cd "$dir" && echo "$line" | sha256sum -c -) >&2 || die "checksum mismatch for $file"
fi
echo "$dir/$file"
