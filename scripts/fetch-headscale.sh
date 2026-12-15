#!/usr/bin/env bash
# Download the official static headscale binary and verify it against the
# release's checksums.txt.
#   fetch-headscale.sh <version> <arch: amd64|arm64> <outfile>
. "$(dirname "$0")/lib.sh"

ver="${1#v}"; arch="$2"; out="$3"
name="headscale_${ver}_linux_${arch}"
base="https://github.com/$HEADSCALE_REPO/releases/download/v$ver"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "Downloading headscale v$ver ($arch)"
fetch "$base/checksums.txt" "$tmp/checksums.txt"
fetch "$base/$name" "$tmp/$name"

expected="$(awk -v n="$name" '$2 == n || $2 == "*"n {print $1}' "$tmp/checksums.txt")"
[ -n "$expected" ] || die "$name not listed in checksums.txt"
actual="$(sha256sum "$tmp/$name" | cut -d' ' -f1)"
[ "$expected" = "$actual" ] || die "checksum mismatch for $name (expected $expected, got $actual)"
log "headscale checksum OK ($actual)"

install -D -m 0755 "$tmp/$name" "$out"
