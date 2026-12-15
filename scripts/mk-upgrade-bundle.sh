#!/usr/bin/env bash
# Create a signed A/B upgrade bundle (.hsup) from mk-sdimage.sh's workdir.
#   mk-upgrade-bundle.sh <workdir> <signing.sec> <out.hsup> <target> <version> <openwrt> <headscale>
#
# The bundle is an uncompressed tar (busybox tar on the device can stream single
# members) with, in this order:
#   manifest       KEY=value lines: format, target, versions, size + sha256 of each member
#   manifest.sig   usign/signify signature of manifest
#   firmware.tar   shared boot files (bootcode.bin, start*.elf, fixup*.dat, config.txt, ...)
#   slot.tar       per-slot boot files (kernel, dtbs, overlays/, cmdline.txt.in, version)
#   rootfs.sqfs    root filesystem
# The device checks the signature against /etc/headscale-os/upgrade-keys/, then
# every member against the manifest (headscale-os-upgrade).
. "$(dirname "$0")/lib.sh"

work="$1"; key="$2"; out="$3"; target="$4"; version="$5"; owrt="$6"; hs="$7"
b="$work/bundle"
rm -rf "$b"
mkdir -p "$b"

tar_opts=(--owner=0 --group=0 --numeric-owner --sort=name --mtime=@0 --format=ustar)
tar -C "$work/firmware" "${tar_opts[@]}" -cf "$b/firmware.tar" .
tar -C "$work/slot" "${tar_opts[@]}" -cf "$b/slot.tar" .
cp "$work/rootfs.sqfs" "$b/rootfs.sqfs"

{
	echo "FORMAT=1"
	echo "TARGET=$target"
	echo "VERSION=$version"
	echo "OPENWRT_VERSION=$owrt"
	echo "HEADSCALE_VERSION=$hs"
	for m in firmware.tar slot.tar rootfs.sqfs; do
		v="$(echo "${m%%.*}" | tr a-z A-Z)"
		echo "${v}_SIZE=$(stat -c %s "$b/$m")"
		echo "${v}_SHA256=$(sha256sum "$b/$m" | cut -d' ' -f1)"
	done
} > "$b/manifest"
signify-openbsd -S -s "$key" -m "$b/manifest" -x "$b/manifest.sig"

tar -C "$b" "${tar_opts[@]}" -cf "$out" manifest manifest.sig firmware.tar slot.tar rootfs.sqfs
rm -rf "$b"
log "Upgrade bundle: $out ($(($(stat -c %s "$out") / 1024 / 1024)) MiB)"
