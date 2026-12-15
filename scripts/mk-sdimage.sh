#!/usr/bin/env bash
# Assemble the headscale-os-pi SD card image from OpenWrt's squashfs factory image.
#   mk-sdimage.sh <factory.img.gz> <workdir> <out.img> <version>
#
# OpenWrt's image has p1 = FAT boot (firmware, kernel, dtbs, overlays) and
# p2 = squashfs rootfs (+ empty space for an overlay). Both are taken apart and
# rearranged, without root, into the A/B layout:
#
#   p1  FAT32 "HEADSCALE"  256 MiB  firmware, config.txt, slot.txt,
#                                   slot-a/ (kernel, dtbs, overlays, cmdline.txt),
#                                   headscale-os/ (user settings, see README)
#   p2  squashfs           256 MiB  rootfs, slot A
#   p3  empty              256 MiB  rootfs, slot B (written by upgrades)
#   p4  ext4 "HSDATA"      rest     created on the device at first boot
#
# The workdir keeps the upgrade payload for mk-upgrade-bundle.sh:
#   rootfs.sqfs  slot/ (cmdline.txt.in with @ROOT@)  firmware/
. "$(dirname "$0")/lib.sh"

factory_gz="$1"; work="$2"; out="$3"; version="$4"
SECT=512
ALIGN=$((4 * 1024 * 1024 / SECT))      # 4 MiB
BOOT_SIZE=$((256 * 1024 * 1024 / SECT))
SLOT_SIZE=$((256 * 1024 * 1024 / SECT))
export MTOOLS_SKIP_CHECK=1

rm -rf "$work"
mkdir -p "$work/boot" "$work/slot" "$work/firmware"

log "Taking OpenWrt's factory image apart"
gzip -dc "$factory_gz" > "$work/factory.img" || [ $? -eq 2 ]   # trailing metadata warning is ok
eval "$(sfdisk -J "$work/factory.img" | python3 -I -c '
import json, sys
p = json.load(sys.stdin)["partitiontable"]["partitions"]
print("P1_START=%d P1_SIZE=%d P2_START=%d P2_SIZE=%d" % (p[0]["start"], p[0]["size"], p[1]["start"], p[1]["size"]))
')"
dd if="$work/factory.img" of="$work/owrt-boot.vfat" bs=$SECT skip="$P1_START" count="$P1_SIZE" status=none
dd if="$work/factory.img" of="$work/owrt-root.bin" bs=$SECT skip="$P2_START" count="$P2_SIZE" status=none
rm -f "$work/factory.img"
mcopy -s -n -i "$work/owrt-boot.vfat" "::*" "$work/boot/"
rm -f "$work/owrt-boot.vfat"

# squashfs: trim the partition to the filesystem (superblock bytes_used), 4 KiB aligned
python3 -I - "$work/owrt-root.bin" "$work/rootfs.sqfs" <<'EOF'
import struct, sys
src, dst = sys.argv[1:3]
with open(src, "rb") as f:
    sb = f.read(96)
    if sb[:4] != b"hsqs":
        sys.exit("p2 of the factory image is not a squashfs")
    (used,) = struct.unpack_from("<Q", sb, 40)
    size = (used + 4095) // 4096 * 4096
    f.seek(0)
    data = f.read(size)
with open(dst, "wb") as f:
    f.write(data)
print(f"squashfs: {used} bytes used, {size} written", file=sys.stderr)
EOF
rm -f "$work/owrt-root.bin"
[ "$(stat -c %s "$work/rootfs.sqfs")" -le $((SLOT_SIZE * SECT)) ] || die "rootfs larger than a slot partition"

# --- split the boot files into shared firmware and the per-slot OS files ----------
b="$work/boot"
shopt -s nullglob
for f in "$b"/bootcode.bin "$b"/start*.elf "$b"/fixup*.dat "$b"/LICENCE.broadcom "$b"/COPYING.linux "$b"/distroconfig.txt; do
	[ -e "$f" ] || continue   # e.g. no bootcode.bin on Pi 4/5 (boot EEPROM)
	mv "$f" "$work/firmware/"
done
for f in "$b"/kernel*.img "$b"/*.dtb; do
	mv "$f" "$work/slot/"
done
[ -d "$b/overlays" ] && mv "$b/overlays" "$work/slot/"
shopt -u nullglob
ls "$work/slot"/kernel*.img >/dev/null 2>&1 || die "no kernel in OpenWrt's boot partition"
# config.txt is ours; cmdline.txt / partuuid.txt are generated
rm -f "$b/config.txt" "$b/cmdline.txt" "$b/partuuid.txt"
[ -z "$(ls -A "$b")" ] || die "unexpected files in OpenWrt's boot partition: $(ls -A "$b" | xargs)"
cp "$REPO_ROOT/config/boot/config.txt" "$work/firmware/config.txt"
cp "$REPO_ROOT/config/boot/cmdline.txt.in" "$work/slot/cmdline.txt.in"
echo "$version" > "$work/slot/version"

# --- partition table ----------------------------------------------------------------
diskid=0
while [ "$diskid" = 0 ] || [ "$diskid" = 00000000 ]; do
	diskid="$(od -An -tx4 -N4 /dev/urandom | tr -d ' \n')"
done
P1=$ALIGN
P2=$((P1 + BOOT_SIZE))
P3=$((P2 + SLOT_SIZE))
END=$((P3 + SLOT_SIZE))
rm -f "$out"
truncate -s $((END * SECT)) "$out"
sfdisk -q "$out" <<EOF
label: dos
label-id: 0x$diskid
unit: sectors

start=$P1, size=$BOOT_SIZE, type=c, bootable
start=$P2, size=$SLOT_SIZE, type=83
start=$P3, size=$SLOT_SIZE, type=83
EOF

# --- FAT32 boot/config partition ------------------------------------------------------
fat="$work/p1.vfat"
mkfs.vfat -F 32 -n HEADSCALE -i "$(od -An -tx4 -N4 /dev/urandom | tr -d ' \n')" -C "$fat" $((BOOT_SIZE * SECT / 1024)) >/dev/null
sed "s|@ROOT@|PARTUUID=$diskid-02|" "$work/slot/cmdline.txt.in" > "$work/cmdline-a.txt"
echo "os_prefix=slot-a/" > "$work/slot.txt"
cp "$work/slot.txt" "$work/tryboot.txt"
mcopy -i "$fat" "$work/firmware"/* ::/
mcopy -i "$fat" "$work/slot.txt" "$work/tryboot.txt" ::/
mmd -i "$fat" ::/slot-a
mcopy -s -i "$fat" "$work/slot"/* ::/slot-a/
mdel -i "$fat" ::/slot-a/cmdline.txt.in
mcopy -i "$fat" "$work/cmdline-a.txt" ::/slot-a/cmdline.txt

# the user folder, ready to edit before the first boot
u="$work/user"
mkdir -p "$u/upgrade" "$u/restore" "$u/backup" "$u/uci"
cp "$REPO_ROOT/files/etc/headscale-os/headscale-os.conf.template" "$u/headscale-os.conf"
cp "$REPO_ROOT/files/etc/headscale/config.template.yaml" "$u/config.yaml"
cp "$REPO_ROOT"/files/usr/share/headscale-os/fat/* "$u/"
for d in upgrade restore backup uci; do
	cp "$REPO_ROOT/files/usr/share/headscale-os/fat-dirs/$d.txt" "$u/$d/README.txt"
done
mcopy -s -i "$fat" "$u" ::/headscale-os
fsck.fat -n "$fat" >/dev/null || die "fsck.fat reports errors on the new FAT partition"
dd if="$fat" of="$out" bs=$SECT seek="$P1" conv=notrunc status=none
dd if="$work/rootfs.sqfs" of="$out" bs=$SECT seek="$P2" conv=notrunc status=none
rm -f "$fat"

echo "$diskid" > "$work/diskid"
log "SD card image: $out ($((END * SECT / 1024 / 1024)) MiB, disk id $diskid, rootfs $(($(stat -c %s "$work/rootfs.sqfs") / 1024 / 1024)) MiB)"
