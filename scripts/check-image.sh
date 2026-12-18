#!/usr/bin/env bash
# Static checks of a built image and upgrade bundle (nothing is booted).
#   check-image.sh [target] [out_dir]
# Runs in the build container (scripts/docker-build.sh --run scripts/check-image.sh <target>)
# and takes seconds. Covers every target, including the boards QEMU cannot boot.
#
# Checks:
#   - release files present, SHA256SUMS correct
#   - partition table: MBR, p1 FAT32 (type c, bootable) 256 MiB at 4 MiB, p2/p3 256 MiB slots,
#     nothing else (p4 is created on the device)
#   - FAT partition: label, firmware, config.txt (slot include, radios off), slot.txt and
#     tryboot.txt -> slot A, slot-a/ kernel, cmdline.txt (PARTUUID of p2, squashfs, our init),
#     version, the board device trees (REQUIRED_DTBS), overlays, the headscale-os/ folder
#   - p2: squashfs; headscale is an arm64 binary; the tools the appliance needs are there;
#     router services, package manager and WiFi are not; release file matches the build
#   - upgrade bundle: members, manifest (target, version, sizes, checksums), signature by a
#     key the image trusts; its rootfs is the one in slot A; the image's own
#     headscale-os-upgrade --check accepts it (run with proot + qemu-user)
#   - IPv6: the image's DHCPv6 script uses only an address assigned by DHCPv6, if there is one
# Env: REQUIRE_RELEASE_KEY=1 also requires the bundle to be signed by a key in
#      config/keys/upgrade/ (release builds), not only by the build's own key.
. "$(dirname "$0")/lib.sh"

load_target "${1:-bcm2710}"
OUT_DIR="$(realpath "${2:-$REPO_ROOT/out/$TARGET}")"
NAME="headscale-os-pi-$TARGET"
WORK="$REPO_ROOT/build/check-$TARGET"
SECT=512
MIB=$((1024 * 1024 / SECT))
export MTOOLS_SKIP_CHECK=1

rm -rf "$WORK"; mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

fails=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
failed() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; fails=$((fails + 1)); }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else failed "$d"; fi; }
t() { eval "$1"; }   # check "description" t '<shell condition>'  (for && chains)

# --- release files ---------------------------------------------------------------------------
log "Release files ($OUT_DIR)"
for f in "$NAME.img.xz" "$NAME.hsup" "$NAME.manifest" "$NAME-build-info.env" SHA256SUMS; do
	[ -s "$OUT_DIR/$f" ] || die "missing $OUT_DIR/$f"
done
check "SHA256SUMS matches the files" sh -c 'cd "$1" && sha256sum -c --quiet SHA256SUMS' _ "$OUT_DIR"
# shellcheck disable=SC1090
. "$OUT_DIR/$NAME-build-info.env"
check "build info is for $TARGET" [ "$TARGET" = "${1:-bcm2710}" ]

xz -dc "$OUT_DIR/$NAME.img.xz" > "$WORK/card.img"
CARD="$WORK/card.img"

# --- partition table ---------------------------------------------------------------------------
log "Partition table"
eval "$(sfdisk -J "$CARD" | python3 -I -c '
import json, sys
t = json.load(sys.stdin)["partitiontable"]
print("LABEL=%s DISKID=%s N=%d" % (t["label"], t["id"].lower().removeprefix("0x"), len(t["partitions"])))
for i, p in enumerate(t["partitions"], 1):
    print("P%d_START=%d P%d_SIZE=%d P%d_TYPE=%s P%d_BOOT=%d" % (i, p["start"], i, p["size"], i, p["type"], i, 1 if p.get("bootable") else 0))
')"
check "MBR (dos) partition table" [ "$LABEL" = dos ]
check "3 partitions (the data partition is created on the device)" [ "$N" = 3 ]
check "p1: FAT32 LBA, bootable, 256 MiB at 4 MiB" t '[ "${P1_TYPE:-}" = c ] && [ "${P1_BOOT:-0}" = 1 ] && [ "${P1_START:-0}" = $((4 * MIB)) ] && [ "${P1_SIZE:-0}" = $((256 * MIB)) ]'
check "p2, p3: 256 MiB Linux slots, contiguous" t '[ "${P2_TYPE:-}" = 83 ] && [ "${P3_TYPE:-}" = 83 ] && [ "${P2_SIZE:-0}" = $((256 * MIB)) ] && [ "${P3_SIZE:-0}" = $((256 * MIB)) ] && [ "${P2_START:-0}" = $((P1_START + P1_SIZE)) ] && [ "${P3_START:-0}" = $((P2_START + P2_SIZE)) ]'
check "the image ends with p3" [ "$(stat -c %s "$CARD")" = $(((P3_START + P3_SIZE) * SECT)) ]
check "disk id is set" t '[ -n "$DISKID" ] && [ "$DISKID" != 00000000 ]'

# --- FAT partition ---------------------------------------------------------------------------
log "FAT partition"
FAT="$CARD@@$((P1_START * SECT))"
fat_has() { mdir -b -i "$FAT" "::/$1" >/dev/null 2>&1; }
fat_cat() { mtype -i "$FAT" "::/$1" | tr -d '\r'; }
dd if="$CARD" of="$WORK/p1.vfat" bs=$SECT skip="$P1_START" count="$P1_SIZE" status=none
check "FAT is clean (fsck.fat -n)" fsck.fat -n "$WORK/p1.vfat"
rm -f "$WORK/p1.vfat"
check "label HEADSCALE" sh -c 'mlabel -s -i "$1" :: | grep -q "HEADSCALE"' _ "$FAT"
case "$TARGET" in
	bcm2710) firmware="bootcode.bin start.elf fixup.dat" ;;
	bcm2711) firmware="start4.elf fixup4.dat" ;;
	*) firmware="" ;;   # Pi 5: the firmware is in the boot EEPROM
esac
for f in $firmware config.txt distroconfig.txt; do
	check "firmware: $f" fat_has "$f"
done
fat_cat config.txt > "$WORK/config.txt" 2>/dev/null || true
check "config.txt includes slot.txt" grep -qx 'include slot.txt' "$WORK/config.txt"
check "config.txt: tryboot section includes tryboot.txt" grep -A1 -x '\[tryboot\]' "$WORK/config.txt"
check "config.txt: WiFi and Bluetooth off" t 'grep -q "^dtoverlay=disable-wifi" "$WORK/config.txt" && grep -q "^dtoverlay=disable-bt" "$WORK/config.txt"'
check "config.txt: gpu_mem=16" grep -qx 'gpu_mem=16' "$WORK/config.txt"
check "slot.txt selects slot A" [ "$(fat_cat slot.txt)" = "os_prefix=slot-a/" ]
check "tryboot.txt selects slot A" [ "$(fat_cat tryboot.txt)" = "os_prefix=slot-a/" ]
check "slot-a has a kernel" sh -c 'mdir -b -i "$1" ::/slot-a | grep -Eq "/kernel[^/]*\.img$"' _ "$FAT"
for d in $REQUIRED_DTBS; do
	check "slot-a/$d" fat_has "slot-a/$d"
done
# every overlay config.txt loads (the firmware silently skips a missing one)
for o in $(sed -n 's/^dtoverlay=\([^,]*\).*/\1/p' "$WORK/config.txt" | sort -u); do
	check "slot-a/overlays/$o.dtbo (config.txt)" fat_has "slot-a/overlays/$o.dtbo"
done
check "slot-a/version is $HEADSCALE_OS_VERSION" [ "$(fat_cat slot-a/version)" = "$HEADSCALE_OS_VERSION" ]
cmdline="$(fat_cat slot-a/cmdline.txt 2>/dev/null || true)"
check "cmdline.txt: one line" [ "$(printf '%s\n' "$cmdline" | grep -c .)" = 1 ]
check "cmdline.txt: root=PARTUUID=$DISKID-02 (p2)" grep -qw "root=PARTUUID=$DISKID-02" <<<"$cmdline"
check "cmdline.txt: read-only squashfs root, headscale-os init" \
	sh -c 'for w in rootfstype=squashfs ro init=/sbin/headscale-os-init; do echo " $1 " | grep -q " $w " || exit 1; done' _ "$cmdline"
check "slot-b is empty" sh -c '! mdir -b -i "$1" ::/slot-b' _ "$FAT"
for f in README.txt headscale-os.conf config.yaml authorized_keys upgrade/README.txt restore/README.txt backup/README.txt uci/README.txt; do
	check "headscale-os/$f" fat_has "headscale-os/$f"
done
check "config.yaml still has CHANGE-ME placeholders" sh -c 'mtype -i "$1" ::/headscale-os/config.yaml | grep -q CHANGE-ME' _ "$FAT"
check "headscale-os.conf: everything commented out" sh -c '! mtype -i "$1" ::/headscale-os/headscale-os.conf | tr -d "\r" | grep -Ev "^[[:space:]]*(#|$)"' _ "$FAT"

# --- root filesystem (slot A) ----------------------------------------------------------------
log "Root filesystem (p2)"
dd if="$CARD" of="$WORK/p2.bin" bs=$SECT skip="$P2_START" count="$P2_SIZE" status=none
# the squashfs itself: superblock bytes_used, rounded up to 4 KiB (as written by mk-sdimage.sh)
used="$(python3 -I -c '
import struct, sys
sb = open(sys.argv[1], "rb").read(96)
print(struct.unpack_from("<Q", sb, 40)[0] if sb[:4] == b"hsqs" else 0)
' "$WORK/p2.bin")"
check "p2 is a squashfs" [ "$used" -gt 0 ]
head -c $(((used + 4095) / 4096 * 4096)) "$WORK/p2.bin" > "$WORK/rootfs.sqfs"
rm -f "$WORK/p2.bin"
ROOTFS="$WORK/rootfs.sqfs"
unsquashfs -lc "$ROOTFS" 2>/dev/null | sed 's|^squashfs-root||' > "$WORK/rootfs.list" || true
has() { grep -qx "$1" "$WORK/rootfs.list"; }
for f in /usr/bin/headscale /sbin/headscale-os-init /sbin/pivot_root /usr/sbin/chroot /sbin/ujail \
	/etc/init.d/headscale /etc/init.d/headscale-os-storage /etc/init.d/headscale-os-data \
	/etc/init.d/headscale-os-upgrade /etc/init.d/headscale-os-time /etc/init.d/headscale-os-status \
	/etc/init.d/headscale-os-log /usr/libexec/headscale-os/logsaver /usr/sbin/headscale-os-log \
	/usr/libexec/headscale-os/config-migrate \
	/usr/sbin/headscale-os-upgrade /usr/sbin/headscale-os-backup /usr/sbin/headscale-os-edit \
	/usr/sbin/mkfs.ext4 /usr/sbin/e2fsck /usr/sbin/fsck.fat /usr/sbin/sfdisk /usr/sbin/partx \
	/usr/bin/usign /usr/bin/sqlite3 /usr/bin/vcgencmd /usr/bin/vcmailbox /etc/capabilities/headscale.json \
	/etc/init.d/banip /usr/bin/banip-service.sh; do
	check "has $f" has "$f"
done
for f in /usr/sbin/dnsmasq /usr/sbin/odhcpd /usr/sbin/uhttpd /usr/sbin/pppd /usr/sbin/hostapd /usr/sbin/wpad \
	/usr/bin/apk /bin/opkg /usr/bin/opkg /etc/init.d/fstab; do
	check "no $f" sh -c '! grep -qx "$1" "$2"' _ "$f" "$WORK/rootfs.list"
done
# banIP brings /www/cgi-bin/banip (remote log events); without a web server it never runs
check "no LuCI" sh -c '! grep -Eq "^/(www/luci-static|usr/lib/lua/luci|www/cgi-bin/luci)" "$1"' _ "$WORK/rootfs.list"
check "no WiFi firmware or driver" sh -c '! grep -Eq "^/lib/firmware/(brcm|cypress)/|/brcmfmac\.ko$" "$1"' _ "$WORK/rootfs.list"
unsquashfs -q -cat "$ROOTFS" usr/bin/headscale 2>/dev/null | head -c 64 > "$WORK/headscale.hdr" || true
check "headscale is an arm64 ELF binary" python3 -I -c '
import struct, sys
h = open(sys.argv[1], "rb").read()
sys.exit(not (h[:4] == b"\x7fELF" and h[4] == 2 and struct.unpack_from("<H", h, 18)[0] == 183))
' "$WORK/headscale.hdr"
unsquashfs -q -cat "$ROOTFS" etc/headscale-os-release > "$WORK/release" 2>/dev/null || true
rel() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$WORK/release"; }
check "release file: version $HEADSCALE_OS_VERSION" [ "$(rel HEADSCALE_OS_VERSION)" = "$HEADSCALE_OS_VERSION" ]
check "release file: target $TARGET, tryboot $TRYBOOT" t '[ "$(rel HEADSCALE_OS_TARGET)" = "$TARGET" ] && [ "$(rel HEADSCALE_OS_TRYBOOT)" = "$TRYBOOT" ]'
check "release file: headscale $HEADSCALE_VERSION, OpenWrt $OPENWRT_VERSION" t '[ "$(rel HEADSCALE_VERSION)" = "$HEADSCALE_VERSION" ] && [ "$(rel OPENWRT_VERSION)" = "$OPENWRT_VERSION" ]'

# trusted upgrade keys, as the device sees them
mkdir -p "$WORK/keys"
while read -r k; do
	unsquashfs -q -cat "$ROOTFS" "${k#/}" > "$WORK/keys/${k##*/}" 2>/dev/null || true
done < <(grep '^/etc/headscale-os/upgrade-keys/.' "$WORK/rootfs.list")
check "the image trusts upgrade keys" sh -c '[ -n "$(ls -A "$1")" ]' _ "$WORK/keys"
for k in "$REPO_ROOT"/config/keys/upgrade/*.pub; do
	[ -e "$k" ] || continue
	fp="$(python3 -I "$REPO_ROOT/scripts/signify-pub.py" --fingerprint "$k")"
	# the key itself (line 2), not the comment: a build signed with this key ships it with its own comment
	check "the image trusts ${k##*/} ($fp)" t '[ "$(sed -n 2p "$k")" = "$(sed -n 2p "$WORK/keys/$fp" 2>/dev/null)" ]'
done
check "the image trusts its build key ($UPGRADE_KEY)" [ -s "$WORK/keys/$UPGRADE_KEY" ]

# --- upgrade bundle ----------------------------------------------------------------------------
log "Upgrade bundle"
B="$WORK/bundle"; mkdir -p "$B"
check "bundle members: manifest manifest.sig firmware.tar slot.tar rootfs.sqfs" \
	[ "$(tar -tf "$OUT_DIR/$NAME.hsup" | xargs)" = "manifest manifest.sig firmware.tar slot.tar rootfs.sqfs" ]
tar -C "$B" -xf "$OUT_DIR/$NAME.hsup"
man() { sed -n "s/^$1=//p" "$B/manifest"; }
check "manifest: format 1, target $TARGET" t '[ "$(man FORMAT)" = 1 ] && [ "$(man TARGET)" = "$TARGET" ]'
check "manifest: version $HEADSCALE_OS_VERSION" [ "$(man VERSION)" = "$HEADSCALE_OS_VERSION" ]
for m in firmware.tar slot.tar rootfs.sqfs; do
	v="$(echo "${m%%.*}" | tr a-z A-Z)"
	size="$(stat -c %s "$B/$m" 2>/dev/null || echo missing)"
	sum="$(sha256sum "$B/$m" 2>/dev/null | cut -d' ' -f1)"
	check "manifest: size and sha256 of $m" t '[ "$(man "${v}_SIZE")" = "$size" ] && [ "$(man "${v}_SHA256")" = "$sum" ]'
done
verified_by() { # <dir with public keys>: names of the keys that verify the manifest
	local k
	for k in "$1"/*; do
		[ -f "$k" ] || continue
		signify-openbsd -V -q -p "$k" -m "$B/manifest" -x "$B/manifest.sig" 2>/dev/null && echo "${k##*/}"
	done
}
check "signed by a key the image trusts" sh -c '[ -n "$1" ]' _ "$(verified_by "$WORK/keys")"
if [ "${REQUIRE_RELEASE_KEY:-0}" = 1 ]; then
	check "signed by the release key (config/keys/upgrade/)" sh -c '[ -n "$1" ]' _ "$(verified_by "$REPO_ROOT/config/keys/upgrade")"
fi
cp "$B/manifest" "$WORK/manifest.bad"; echo "VERSION=tampered" >> "$WORK/manifest.bad"
check "a changed manifest fails the signature check" sh -c '! signify-openbsd -V -q -p "$1" -m "$2" -x "$3"' _ \
	"$WORK/keys/$UPGRADE_KEY" "$WORK/manifest.bad" "$B/manifest.sig"
# the device's own upgrade command and tools (arm64, busybox) on the real bundle: finds commands
# the image lacks, which the checks above with the build container's tools cannot see
R="$WORK/rootfs"
unsquashfs -q -n -no-xattrs -d "$R" "$ROOTFS" >/dev/null 2>&1 || true   # device nodes need root
mkdir -p "$R/data"
cp "$OUT_DIR/$NAME.hsup" "$R/data/bundle.hsup"
if devout="$(proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / \
		/usr/sbin/headscale-os-upgrade --check /data/bundle.hsup 2>&1)"; then
	pass "the image's own headscale-os-upgrade accepts the bundle"
else
	failed "the image's own headscale-os-upgrade accepts the bundle: $devout"
fi
check "the image's own tools ran without errors" sh -c '! echo "$1" | grep -q "not found"' _ "$devout"
# a bundle from a URL: a stand-in for uclient-fetch serves .../bundle.hsup, anything else is a 404
rm -f "$R/bin/uclient-fetch"
cat > "$R/bin/uclient-fetch" <<'X'
#!/bin/sh
while [ $# -gt 1 ]; do [ "$1" = -O ] && { o="$2"; shift; }; shift; done
case "$1" in */bundle.hsup) cp /data/bundle.hsup "$o" ;; *) echo "HTTP error 404" >&2; exit 4 ;; esac
X
chmod 755 "$R/bin/uclient-fetch"
upg() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /usr/sbin/headscale-os-upgrade "$@" 2>&1; }
check "a bundle from a URL is downloaded and accepted" sh -c 'echo "$1" | grep -q "^OK: "' _ "$(upg --check https://example.com/bundle.hsup)"
rc=0; out="$(upg --check https://example.com/missing.hsup)" || rc=$?
check "a failed download is reported as one" sh -c '[ "$1" != 0 ] && echo "$2" | grep -q "download failed: https://example.com/missing.hsup" && ! echo "$2" | grep -q "not found"' _ "$rc" "$out"
check "no download is left behind" [ ! -e "$R/data/upgrade/download.hsup" ]
# IPv6: /etc/uci-defaults/91-headscale-os-ipv6 changes OpenWrt's DHCPv6 script; run the result
cat > "$R/data/v6.sh" <<'X'
sh /etc/uci-defaults/91-headscale-os-ipv6; sh /etc/uci-defaults/91-headscale-os-ipv6
: > /etc/config/network; uci set network.wan6=interface; [ -z "$3" ] || uci set network.wan6.ip6ifaceid="$3"; uci commit network
cat > /lib/netifd/netifd-proto.sh <<'Y'
proto_add_ipv6_address() { echo "addr $1"; }
proto_add_ipv6_route() { echo "route $1/$2 from $6"; }
for n in proto_init_update proto_add_dns_server proto_add_dns_search proto_add_ipv6_prefix proto_add_data proto_close_data proto_send_update; do eval "$n() { :; }"; done
Y
echo 'network_generate_iface_iaid() { eval "$1=1"; }' > /lib/functions/network.sh
INTERFACE=wan6 IFACE_464XLAT=0 ADDRESSES="$1" RA_ADDRESSES="$2" RA_ROUTES="::/0,fe80::1,1800,512" sh /lib/netifd/dhcpv6.script lo updated
X
v6() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /bin/sh /data/v6.sh "$@" 2>&1 | grep '^addr\|^route' | xargs; }
assigned="2001:db8::730/128,3600,7200" slaac="2001:db8::aaaa/64,3600,7200"
check "IPv6: only the assigned address if there is one" [ "$(v6 "$assigned" "$slaac")" = "addr 2001:db8::730 route ::/0 from 2001:db8::730/128" ]
check "IPv6: SLAAC without an assigned address" [ "$(v6 "" "$slaac")" = "addr 2001:db8::aaaa route ::/0 from 2001:db8::aaaa/64" ]
check "IPv6: NET_IPV6_IFACEID keeps the SLAAC address" [ "$(v6 "$assigned" "$slaac" ::253 | grep -o addr | wc -l)" = 2 ]
check "bundle rootfs is the image's slot A rootfs" cmp -s "$B/rootfs.sqfs" "$ROOTFS"
check "slot.tar: kernel, cmdline template, version" sh -c 'l="$(tar -tf "$1")"; echo "$l" | grep -Eq "^\./kernel[^/]*\.img$" && echo "$l" | grep -qx "./cmdline.txt.in" && echo "$l" | grep -qx "./version"' _ "$B/slot.tar"
check "slot.tar: cmdline template uses @ROOT@" sh -c 'tar -xOf "$1" ./cmdline.txt.in | grep -q "root=@ROOT@"' _ "$B/slot.tar"
check "firmware.tar: config.txt" sh -c 'tar -tf "$1" | grep -qx "./config.txt"' _ "$B/firmware.tar"

echo
[ "$fails" -eq 0 ] || die "$fails check(s) failed"
log "All checks passed ($TARGET)"
