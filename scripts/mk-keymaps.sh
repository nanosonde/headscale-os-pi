#!/usr/bin/env bash
# Compile console keymaps into the kernel's binary keymap format.
#   mk-keymaps.sh <out-dir>
#
# Sources are the keymaps of Debian's console-data package (the classic kbd
# keymaps, e.g. de-latin1-nodeadkeys, fr-latin9, uk, us). Each one is compiled
# with "loadkeys --bkeymap" into <out-dir>/<name>.bmap, the format of
# busybox loadkmap. The device loads them with /usr/sbin/headscale-os-keymap.
# Maps that loadkeys cannot express in this format are skipped.
. "$(dirname "$0")/lib.sh"

out="${1:?usage: mk-keymaps.sh <out-dir>}"
src="${KEYMAP_SRC:-/usr/share/keymaps/i386}"

command -v loadkeys >/dev/null || die "loadkeys not found (install kbd)"
[ -d "$src" ] || die "$src not found (install console-data)"

mkdir -p "$out"
n=0 skipped=()
while IFS= read -r f; do
	name="$(basename "$f" .kmap.gz)"
	[ -e "$out/$name.bmap" ] && { skipped+=("$name(duplicate)"); continue; }
	if loadkeys -q -b "$f" > "$out/$name.bmap" 2>/dev/null \
		&& [ "$(head -c 7 "$out/$name.bmap")" = bkeymap ]; then
		n=$((n + 1))
	else
		rm -f "$out/$name.bmap"
		skipped+=("$name")
	fi
done < <(find "$src" -path "$src/include" -prune -o -name '*.kmap.gz' -print | sort)

[ "$n" -gt 0 ] || die "no keymaps compiled from $src"
log "Compiled $n keymaps ($(du -sh "$out" | cut -f1)), skipped ${#skipped[@]}: ${skipped[*]:-none}"
