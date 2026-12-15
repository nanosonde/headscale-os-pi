#!/usr/bin/env bash
# Boot the SD card image in QEMU (raspi3b machine) and check it end to end.
#   qemu-smoketest.sh [target] [out_dir]
# Runs in the build container (scripts/docker-build.sh --run scripts/qemu-smoketest.sh).
#
# QEMU does not run the Raspberry Pi firmware. This script plays its part: it
# reads slot.txt from the card's FAT partition and boots that slot's kernel,
# device tree and cmdline.txt, and it "power-cycles" the board whenever the
# guest reboots. The rest is the real image on an emulated SD card, with a USB
# network adapter (QEMU usb-net, cdc_ether: "usb0").
# QEMU-only adjustments, in the device tree and on the command line:
#   - the watchdog node is disabled: QEMU resets at once when it is armed
#     (QEMU issue #3260)
#   - the SD controller (sdhost) uses DMA only (brcm,pio-limit 0): QEMU's sdhost
#     stalls in PIO mode while the USB network adapter receives data ("fsm 1,
#     hsts 00000000", "PIO read timeout - EDM 00010801", then I/O errors that
#     damage the FAT partition). Seen with QEMU 10.0 and master (11.2.50). The
#     card on the SDHCI controller (mmc@7e300000) is no way around it: data
#     arrives corrupted there.
#   - the console is the PL011 (ttyAMA1 without the firmware's overlays)
#
# Scenarios:
#   1. Fresh card, as written by Raspberry Pi Imager: first boot creates and
#      formats the data partition; / is a tmpfs overlay on the read-only
#      squashfs; the uplink is found automatically (usb0); headscale refuses
#      to start with CHANGE-ME left; status.txt appears on the FAT partition.
#   2. Settings written onto the FAT partition (as from Windows: UTF-8 BOM and
#      CRLF): SSH key login; headscale runs as uid 900 with no capabilities and
#      GOMEMLIMIT; /health through tcp/443; policy imported with comments; a bot
#      login gets its source blocked (banIP), the uplink subnet never; a
#      WireGuard peer connects to the server mode (over loopback); policy
#      renamed on the card; backup to the card; a reboot keeps users and
#      forgets runtime changes outside /data.
#   2c. From scratch: a fresh card with nothing but the backup file in
#      headscale-os/restore/ comes up as the same server: settings, SSH login and
#      host key, users, policy, noise key, DHCP client ID.
#   3. A/B upgrade dropped into headscale-os/upgrade/: installed into slot B,
#      booted as a trial, committed; data kept. A tampered bundle is refused.
#   4. A broken upgrade (headscale fails in the new slot) is rolled back after
#      the trial timeout: slot A is booted again and the database snapshot is
#      restored. The trial timeout is 600 s (UPGRADE_TRIAL_TIMEOUT), so this
#      scenario takes over 10 minutes.
#   The bundles for 3 and 4 are written onto the FAT partition while the board
#   is off, not copied over SSH. SMOKETEST_UPGRADE=0 skips 3 and 4.
. "$(dirname "$0")/lib.sh"

load_target "${1:-bcm2710}"
[ "${QEMU_SMOKETEST:-0}" = 1 ] || { log "no QEMU smoketest for $TARGET (QEMU emulates only the Pi 3)"; exit 0; }
OUT_DIR="$(realpath "${2:-$REPO_ROOT/out/$TARGET}")"
NAME="headscale-os-pi-$TARGET"
WORK="$REPO_ROOT/build/smoketest-$TARGET"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-480}"
. "$OUT_DIR/$NAME-build-info.env"
export MTOOLS_SKIP_CHECK=1
FAT_OFF=$((8192 * 512))
SSH_PORT=$((20000 + RANDOM % 10000))
HTTP_PORT=$((SSH_PORT + 1))

rm -rf "$WORK"; mkdir -p "$WORK/boot"
CARD="$WORK/card.img"
QEMU_PID=""
MUX_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hsos-mux.XXXXXX")"
cleanup() {
	ssh -o ControlPath="$MUX_DIR/m" -O exit mux 2>/dev/null || true
	rm -rf "$MUX_DIR"
	[ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
	true
}
trap cleanup EXIT

fails=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
failed() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; fails=$((fails + 1)); }
# check <description> <command...>: on failure, the command's last output lines follow the FAIL line
check() {
	local d="$1" out; shift
	if out="$("$@" 2>&1)"; then pass "$d"; else failed "$d"; [ -z "$out" ] || printf '%s\n' "$out" | tail -n 20 | sed 's/^/       | /'; fi
}

# --- FAT partition of the card (mtools, no root) ---------------------------------
fat_get() { mcopy -o -i "$CARD@@$FAT_OFF" "::/$1" "$2"; }
fat_put() { mcopy -o -i "$CARD@@$FAT_OFF" "$1" "::/$2"; }
fat_cat() { mtype -i "$CARD@@$FAT_OFF" "::/$1" 2>/dev/null | tr -d '\r'; }
fat_has() { mdir -b -i "$CARD@@$FAT_OFF" "::/$1" >/dev/null 2>&1; }
fat_ls() { mdir -b -i "$CARD@@$FAT_OFF" "::/$1" 2>/dev/null; }
fat_rm() { mdel -i "$CARD@@$FAT_OFF" "::/$1" 2>/dev/null || true; }
# a file from the card's data partition (ext4, p4), while the board is off
data_cat() {
	local start
	start="$(sfdisk -d "$CARD" | sed -n 's/^[^ ]*4 : start= *\([0-9]*\),.*/\1/p')"
	debugfs -R "cat /$1" "$CARD?offset=$((start * 512))" 2>/dev/null
}

# --- the "firmware" ------------------------------------------------------------------
SERIAL_SOCK="$WORK/serial.sock"
BOOTED_SLOT=""
boot_card() {
	# boot_card <serial-log>: boot the slot selected in slot.txt
	local logf="$1" slot cmdline
	slot="$(fat_cat slot.txt | sed -n 's|^os_prefix=slot-\([ab]\)/.*|\1|p' | tail -n 1)"
	[ -n "$slot" ] || die "slot.txt selects no slot"
	BOOTED_SLOT="$slot"
	fat_get "slot-$slot/kernel8.img" "$WORK/boot/kernel8.img"
	fat_get "slot-$slot/$QEMU_DTB" "$WORK/boot/qemu.dtb"
	cmdline="$(fat_cat "slot-$slot/cmdline.txt" | head -n 1)"
	[ -n "$cmdline" ] || die "slot-$slot/cmdline.txt missing"
	for n in $(fdtget -l "$WORK/boot/qemu.dtb" /soc | grep '^watchdog'); do
		fdtput -t s "$WORK/boot/qemu.dtb" "/soc/$n" status disabled
	done
	# DMA for every SD transfer (default brcm,pio-limit 1: single blocks by PIO);
	# QEMU's sdhost stalls in PIO mode while the USB network adapter is busy
	fdtput -t u "$WORK/boot/qemu.dtb" /soc/mmc@7e202000 brcm,pio-limit 0
	cmdline="$(echo "$cmdline" | sed -e 's/console=tty1 //' -e 's/console=serial0,115200/console=ttyAMA1,115200/')"
	log "booting slot $slot: $cmdline"
	rm -f "$SERIAL_SOCK"
	qemu-system-aarch64 -M raspi3b -m 1G -kernel "$WORK/boot/kernel8.img" -dtb "$WORK/boot/qemu.dtb" \
		-append "$cmdline" -drive "if=sd,format=raw,file=$CARD" -display none -monitor none \
		-chardev "socket,id=ser0,path=$SERIAL_SOCK,server=on,wait=off,logfile=$logf" -serial chardev:ser0 \
		-usb -device usb-net,netdev=n0 \
		-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,hostfwd=tcp:127.0.0.1:$HTTP_PORT-:443" \
		>"$logf.qemu" 2>&1 &
	QEMU_PID=$!
}

qemu_stop() {
	ssh -o ControlPath="$MUX_DIR/m" -O exit mux 2>/dev/null || true
	[ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null; wait "$QEMU_PID" 2>/dev/null || true; QEMU_PID=""
}

wait_log() {
	# wait_log <log> <regex> <timeout>
	local i=0
	until grep -qaE "$2" "$1" 2>/dev/null; do
		i=$((i + 5)); [ $i -ge "$3" ] && { log "timeout waiting for /$2/ in ${1##*/}"; return 1; }
		kill -0 "$QEMU_PID" 2>/dev/null || { log "QEMU exited"; return 1; }
		sleep 5
	done
}

wait_reset() {
	# wait_reset <log> <timeout>: the guest rebooted or powered off -> "power off" QEMU
	wait_log "$1" 'reboot: (Restarting system|Power down|Power off not available)' "$2" || return 1
	sleep 2
	qemu_stop
}

console() { python3 -I "$REPO_ROOT/scripts/serial-console.py" "$SERIAL_SOCK" "$@"; }

SSH=(ssh -q -p "$SSH_PORT" -i "$WORK/id_ed25519" -o BatchMode=yes -o ConnectTimeout=5
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o ControlMaster=auto -o ControlPath="$MUX_DIR/m" -o ControlPersist=30
	-o ServerAliveInterval=2 -o ServerAliveCountMax=3 root@127.0.0.1)
gssh() { "${SSH[@]}" "$@"; }
# guest shell snippets: the headscale server's PID (not the ujail wrapper, the
# init script or a CLI call), and "the server answers"
HSPID='$(for p in $(pidof headscale); do [ "$(readlink /proc/$p/exe)" = /usr/bin/headscale ] && tr "\\0" " " < /proc/$p/cmdline | grep -q " serve " && echo $p; done | head -n1)'
HS_SERVING='[ -S /var/run/headscale/headscale.sock ] && headscale users list >/dev/null 2>&1'

wait_for() {
	# wait_for <description> <timeout> <command...>
	# on timeout, the last attempt's output goes to stderr (shown by check)
	local what="$1" t="$2" i=0 out; shift 2
	while ! out="$("$@" 2>&1)"; do
		i=$((i + 5)); [ $i -ge "$t" ] && { log "timeout waiting for $what"; [ -z "$out" ] || printf '%s\n' "$out" >&2; return 1; }
		sleep 5
	done
}

# --- test data ------------------------------------------------------------------------
log "Preparing the card"
xz -dc "$OUT_DIR/$NAME.img.xz" > "$CARD"
# QEMU's SD card must be a power of two; the free space becomes the data partition
qemu-img resize -q -f raw "$CARD" 1G
ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_ed25519"

sed -e 's|https://CHANGE-ME.example.com|http://smoketest.invalid|' \
	-e 's|"CHANGE-ME@example.com"|""|' \
	-e 's|"CHANGE-ME.example.com"|""|' \
	-e 's|CHANGE-ME.tailnet.internal|smoketest.tailnet.internal|' \
	-e '/controlplane.tailscale.com/d' -e 's|^  urls:$|  urls: []|' \
	"$REPO_ROOT/files/etc/headscale/config.template.yaml" | sed 's/$/\r/' > "$WORK/config.yaml"
! grep -v '^[[:space:]]*#' "$WORK/config.yaml" | grep -q CHANGE-ME || die "test config still contains CHANGE-ME"
# the key pair of a WireGuard peer: the last 32 bytes of the DER encodings
openssl genpkey -algorithm X25519 -outform DER -out "$WORK/wg-peer.der"
WG_PEER_KEY="$(tail -c 32 "$WORK/wg-peer.der" | base64)"
WG_PEER_PUB="$(openssl pkey -inform DER -in "$WORK/wg-peer.der" -pubout -outform DER | tail -c 32 | base64)"
# as written by Windows Notepad: UTF-8 BOM, CRLF line endings
{ printf '\357\273\277'; printf '%s\r\n' '# smoketest' 'SSH_ENABLE="1"' 'SSH_ALLOW_FROM="10.0.2.2/32"' \
	'TIME_WAIT="0"' 'BACKUP_INTERVAL="0"' 'UPGRADE_TRIAL_TIMEOUT="600"' \
	'WG_ENABLE="1"' 'WG_MODE="server"' 'WG_ADDRESS="10.99.0.1/24"' \
	"WG_PEER1_PUBLIC_KEY=\"$WG_PEER_PUB\"" 'WG_PEER1_ALLOWED_IPS="10.99.0.2/32"'; } > "$WORK/headscale-os.conf"
{ printf '%s\r\n' "$(cat "$WORK/id_ed25519.pub")"; } > "$WORK/authorized_keys"
cat > "$WORK/policy.hujson" <<'POLICY'
// smoketest policy
{
  "groups": { "group:smoketest": ["smoketest@"] },
  // smoketest-comment: must survive the import
  "acls": [{ "action": "accept", "src": ["*"], "dst": ["*:*"] }],
}
POLICY

# upgrade bundles from this build's payload (build/image-<target>), signed with the build's key
IMG_WORK="$REPO_ROOT/build/image-$TARGET"
KEY="${UPGRADE_SIGNING_KEY_FILE:-$REPO_ROOT/build/upgrade-signing.sec}"
[ -d "$IMG_WORK" ] && [ -f "$KEY" ] || die "needs $IMG_WORK and $KEY from scripts/build.sh"
mk_bundle() {
	# mk_bundle <version> <out> [broken]
	local w="$WORK/bundle-work"
	rm -rf "$w"; mkdir -p "$w"
	cp -a "$IMG_WORK/firmware" "$IMG_WORK/slot" "$w/"
	echo "$1" > "$w/slot/version"
	if [ "${3:-}" = broken ]; then
		# a "new version" whose headscale fails to start
		# device nodes can't be unpacked without root: re-added as pseudo files
		unsquashfs -q -no-xattrs -excludes -d "$w/root" "$IMG_WORK/rootfs.sqfs" dev/console >/dev/null
		printf '#!/bin/sh\necho "smoketest: broken headscale" >&2\nexit 1\n' > "$w/root/usr/bin/headscale"
		chmod 0755 "$w/root/usr/bin/headscale"
		mksquashfs "$w/root" "$w/rootfs.sqfs" -comp xz -all-root -noappend -quiet \
			-p "dev/console c 600 0 0 5 1" >/dev/null
	else
		cp "$IMG_WORK/rootfs.sqfs" "$w/rootfs.sqfs"
	fi
	"$REPO_ROOT/scripts/mk-upgrade-bundle.sh" "$w" "$KEY" "$2" "$TARGET" "$1" "$OPENWRT_VERSION" "$HEADSCALE_VERSION" 2>/dev/null
	rm -rf "$w"
}
V2="$HEADSCALE_OS_VERSION-smoke2"
V3="$HEADSCALE_OS_VERSION-smoke3"
mk_bundle "$V2" "$WORK/v2.hsup"
mk_bundle "$V3" "$WORK/broken.hsup" broken
# tampered: the manifest no longer matches its signature
mkdir -p "$WORK/tamper" && tar -xf "$WORK/v2.hsup" -C "$WORK/tamper"
sed -i 's/^VERSION=.*/VERSION=evil/' "$WORK/tamper/manifest"
tar -C "$WORK/tamper" -cf "$WORK/tampered.hsup" manifest manifest.sig firmware.tar slot.tar rootfs.sqfs
rm -rf "$WORK/tamper"

# --- static checks of the fresh card ----------------------------------------------------
log "Checking the fresh card"
check "card has 3 partitions (p4 is created on the device)" sh -c '[ "$(sfdisk -d "$1" | grep -c "^/")" = 3 ]' _ "$CARD"
check "FAT label is HEADSCALE" sh -c 'mlabel -s -i "$1@@$2" :: | grep -q HEADSCALE' _ "$CARD" "$FAT_OFF"
check "settings folder is ready to edit" sh -c 'mtype -i "$1@@$2" ::/headscale-os/config.yaml | grep -q CHANGE-ME' _ "$CARD" "$FAT_OFF"
check "slot.txt selects slot A" sh -c '[ "$(mtype -i "$1@@$2" ::/slot.txt)" = "os_prefix=slot-a/" ]' _ "$CARD" "$FAT_OFF"
check "Zero 2 W device tree in slot A" fat_has slot-a/bcm2710-rpi-zero-2-w.dtb

# --- 1: fresh card ----------------------------------------------------------------------------
log "Scenario 1: first boot of a fresh card"
L1="$WORK/serial-1.log"
boot_card "$L1"
check "first boot creates the data partition" wait_log "$L1" 'creating the data partition mmcblk0p4' "$BOOT_TIMEOUT"
check "headscale refuses to start with CHANGE-ME" wait_log "$L1" 'headscale NOT started: edit headscale-os/config.yaml' "$BOOT_TIMEOUT"
check "/ is a tmpfs overlay on the read-only squashfs" console send:'\r' expect:'> $' send:'5\r' expect:'root shell' \
	send:"grep -q '^overlay / overlay' /proc/mounts && grep -q '^/dev/root /rom squashfs ro' /proc/mounts && echo OK-\$((100+1))\r" expect:'OK-101'
check "the squashfs can't be written" console send:"touch /rom/x 2>/dev/null || echo OK-\$((100+2))\r" expect:'OK-102'
check "FAT on /boot read-only, ext4 on /data" console \
	send:"grep -q '^/dev/mmcblk0p1 /boot vfat ro' /proc/mounts && grep -q '^/dev/mmcblk0p4 /data ext4 rw' /proc/mounts && echo OK-\$((100+3))\r" expect:'OK-103'
check "the USB network adapter is the uplink (auto)" console send:'cat /var/run/headscale-os/uplink\r' expect:'(?m)^usb0 \(auto\)'
check "no WiFi device" console send:'ls /sys/class/net | grep -q wlan || echo OK-$((100+5))\r' expect:'OK-105'
console send:'sleep 20; poweroff\r' expect:'poweroff' >/dev/null 2>&1
wait_reset "$L1" 300 || qemu_stop
check "card has 4 partitions now" sh -c '[ "$(sfdisk -d "$1" | grep -c "^/")" = 4 ]' _ "$CARD"
check "status.txt on the card says why headscale is not running" sh -c 'mtype -i "$1@@$2" ::/headscale-os/status.txt | grep -q "headscale   : NOT running - .*CHANGE-ME"' _ "$CARD" "$FAT_OFF"

# --- 2: configured ----------------------------------------------------------------------------
log "Scenario 2: settings from the SD card (BOM + CRLF)"
fat_put "$WORK/config.yaml" headscale-os/config.yaml
fat_put "$WORK/headscale-os.conf" headscale-os/headscale-os.conf
fat_put "$WORK/authorized_keys" headscale-os/authorized_keys
fat_put "$WORK/policy.hujson" headscale-os/policy.hujson
L2="$WORK/serial-2.log"
boot_card "$L2"
if wait_for "SSH" "$BOOT_TIMEOUT" gssh true; then
	pass "SSH key login (settings with BOM and CRLF were read)"
	wait_for "headscale" 600 gssh "$HS_SERVING" || true
	check "headscale runs jailed as uid 900" gssh "grep -q '^Uid:[[:space:]]*900' /proc/$HSPID/status"
	check "headscale has no capabilities and no_new_privs" gssh "grep -q '^CapEff:[[:space:]]*0000000000000000' /proc/$HSPID/status && grep -q '^NoNewPrivs:[[:space:]]*1' /proc/$HSPID/status"
	check "headscale runs with GOMEMLIMIT" gssh "tr '\\0' '\\n' < /proc/$HSPID/environ | grep -q '^GOMEMLIMIT=[0-9]*MiB'"
	check "/health answers on tcp/443" wait_for "/health" 120 curl -fsS "http://127.0.0.1:$HTTP_PORT/health"
	check "ACL policy imported with its comments" wait_for "policy comments" 120 gssh 'headscale policy get | grep -q smoketest-comment'
	# SSH bans: a bot login from a documentation address is blocked, the uplink subnet (this host) never
	check "SSH bans: a source of a bot login is blocked" wait_for "banIP" 180 gssh \
		'nft list table inet banIP >/dev/null && logger -p authpriv.warn -t dropbear "Login attempt for nonexistent user from 203.0.113.7:4242" && sleep 3 && nft get element inet banIP blocklist.v4 "{ 203.0.113.7 }"'
	check "SSH bans: the uplink subnet is never blocked" gssh 'nft get element inet banIP allowlist.v4 "{ 10.0.2.2 }" && grep -q "bots blocked for 24h" /var/run/headscale-os/ssh'
	# WireGuard server: a second interface on the Pi plays the peer
	check "WireGuard server: the port is open on the uplink" gssh 'nft list chain inet fw4 input_wan | grep -q "udp dport 51820 .*accept"'
	check "WireGuard server: bans leave the port open" gssh 'nft list table inet banIP | grep -q "dport.*51820.*accept"'
	gssh "umask 077; echo '$WG_PEER_KEY' > /tmp/wgpeer.key; ip link add dev wgpeer type wireguard && wg set wgpeer private-key /tmp/wgpeer.key peer \"\$(cat /data/wireguard/public.key)\" endpoint 127.0.0.1:51820 allowed-ips 10.99.0.1/32 persistent-keepalive 5 && ip link set wgpeer up" || true
	check "WireGuard server: a peer connects" wait_for "WireGuard handshake" 60 gssh '[ "$(wg show wg0 latest-handshakes | cut -f 2)" -gt 0 ]'
	check "WireGuard server: the connection is logged" wait_for "WireGuard log" 90 gssh 'logread | grep -q "WireGuard: peer 1 (10.99.0.2/32) connected from 127.0.0.1:"'
	check "WireGuard server: status.txt lists the peer" wait_for "status.txt" 120 gssh 'grep -q "^  *peer 1 (10.99.0.2/32): connected from 127.0.0.1 since" /boot/headscale-os/status.txt'
	gssh 'ip link del dev wgpeer; rm -f /tmp/wgpeer.key' || true
	check "create a user" gssh 'headscale users create alice'
	check "backup to the SD card" gssh 'headscale-os-backup'
	check "the log is kept in /data/log" gssh 'logger -t smoketest before-reboot-1; sleep 1; headscale-os-log before-reboot-1 | grep -q smoketest'
	gssh 'logger -t smoketest before-reboot-2' || true
	gssh 'touch /etc/smoketest-volatile; free -m; ps w | grep -E "[h]eadscale serve"' > "$WORK/memory.txt" 2>&1 || true
	check "the DHCP client ID is the one kept in /data" gssh '[ -s /data/duid ] && [ "$(uci get network.globals.dhcp_default_duid)" = "$(cat /data/duid)" ]'
	DUID="$(gssh 'cat /data/duid' || true)"
	# no saved time from before the shutdown: only the shutdown itself can write the new one
	BEFORE="$(gssh 'echo 0 > /data/clock; date +%s; reboot' || true)"
	if wait_reset "$L2" 300; then
		SAVED="$(data_cat clock || true)"
		log "time before the reboot: ${BEFORE:-?}, saved on the card: ${SAVED:-?}"
		check "the clock is saved at shutdown" [ "${SAVED:-0}" -ge "${BEFORE:-9999999999}" ]
		boot_card "$WORK/serial-2b.log"
		if wait_for "SSH after reboot" "$BOOT_TIMEOUT" gssh true; then
			wait_for "headscale" 600 gssh "$HS_SERVING" || true
			check "users survive a reboot" wait_for "alice" 120 gssh 'headscale users list | grep -q alice'
			check "the DHCP client ID survives a reboot" gssh "[ -n '$DUID' ] && [ \"\$(uci get network.globals.dhcp_default_duid)\" = '$DUID' ]"
			check "the log survives a reboot, with the last lines before it" gssh 'headscale-os-log before-reboot-1 | grep -q smoketest && headscale-os-log before-reboot-2 | grep -q smoketest'
			check "the log has no doubled lines" gssh '[ "$(headscale-os-log before-reboot-1 | wc -l)" = 1 ]'
			check "the log of all three boots is kept, from their first line" gssh '[ "$(headscale-os-log "kernel: .*Linux version" | wc -l)" = 3 ]'
			check "runtime changes outside /data are gone" gssh '[ ! -e /etc/smoketest-volatile ]'
		else
			failed "SSH after reboot"
		fi
	else
		failed "reboot"
	fi
	IDENTITY='sha256sum /etc/dropbear/dropbear_ed25519_host_key /data/headscale/noise_private.key /data/duid; headscale users list -o json; headscale policy get'
	OLD_ID="$(gssh "$IDENTITY" || true)"
	gssh 'poweroff' || true
	wait_reset "$WORK/serial-2b.log" 300 || qemu_stop
	check "policy.hujson renamed on the card after the import" sh -c 'mdir -b -i "$1@@$2" ::/headscale-os | grep -q "policy.hujson.imported" && ! mdir -b -i "$1@@$2" ::/headscale-os | grep -q "policy.hujson$"' _ "$CARD" "$FAT_OFF"
	check "backup file on the card" sh -c 'mdir -b -i "$1@@$2" ::/headscale-os/backup | grep -q "headscale-backup-.*\.tar\.gz"' _ "$CARD" "$FAT_OFF"

	log "Scenario 2c: a fresh card with only the backup"
	backup="$(fat_ls headscale-os/backup | sed -n 's|.*/\(headscale-backup-.*\.tar\.gz\)$|\1|p' | sort | tail -n 1)"
	fat_get "headscale-os/backup/$backup" "$WORK/$backup" || true
	mv "$CARD" "$WORK/card-old.img"
	xz -dc "$OUT_DIR/$NAME.img.xz" > "$CARD"
	qemu-img resize -q -f raw "$CARD" 1G
	fat_put "$WORK/$backup" "headscale-os/restore/$backup"
	boot_card "$WORK/serial-2c.log"
	if wait_for "SSH on the new card" "$BOOT_TIMEOUT" gssh true; then
		pass "restored: SSH login with the old key"
		wait_for "headscale" 600 gssh "$HS_SERVING" || true
		check "restored: /health answers" wait_for "/health" 120 curl -fsS "http://127.0.0.1:$HTTP_PORT/health"
		NEW_ID="$(gssh "$IDENTITY" || true)"
		check "restored: same host key, noise key, DHCP client ID, users and policy" sh -c '[ -n "$1" ] && [ "$1" = "$2" ]' _ "$OLD_ID" "$NEW_ID"
		check "restored: alice and the policy's comment are there" sh -c 'echo "$1" | grep -q alice && echo "$1" | grep -q smoketest-comment' _ "$NEW_ID"
		gssh 'cat /boot/headscale-os/restore/result.txt' || true
		gssh 'poweroff' || true
		wait_reset "$WORK/serial-2c.log" 300 || qemu_stop
		for f in config.yaml headscale-os.conf authorized_keys; do
			fat_get "headscale-os/$f" "$WORK/restored.tmp" || true
			check "restored: $f is the file from the old card" cmp "$WORK/$f" "$WORK/restored.tmp"
		done
	else
		failed "SSH on the new card"
		qemu_stop
	fi
	mv "$WORK/card-old.img" "$CARD"
else
	failed "SSH key login"
	qemu_stop
fi

if [ "${SMOKETEST_UPGRADE:-1}" != 1 ]; then
	log "Scenarios 3 and 4 (upgrade, rollback) skipped: SMOKETEST_UPGRADE=0"
else
# --- 3: A/B upgrade --------------------------------------------------------------------------
log "Scenario 3: upgrade dropped onto the SD card"
fat_put "$WORK/v2.hsup" headscale-os/upgrade/headscale-os-pi-$TARGET.hsup
L3="$WORK/serial-3.log"
boot_card "$L3"
check "bundle installed, reboot into the trial" wait_reset "$L3" $((BOOT_TIMEOUT + 1200))
check "slot.txt selects slot B for the trial" sh -c '[ "$(mtype -i "$1@@$2" ::/slot.txt | tr -d "\r")" = "os_prefix=slot-b/" ]' _ "$CARD" "$FAT_OFF"
# the bundles for the next steps go onto the card while the board is off: much
# faster than SSH through QEMU's USB network adapter (~110 KB/s). Outside
# headscale-os/upgrade/, so nothing installs them at boot.
mmd -i "$CARD@@$FAT_OFF" ::/smoketest 2>/dev/null || true
fat_put "$WORK/tampered.hsup" smoketest/tampered.hsup
fat_put "$WORK/broken.hsup" smoketest/broken.hsup
boot_card "$WORK/serial-3b.log"
if [ "$BOOTED_SLOT" = b ] && wait_for "SSH in slot B" "$BOOT_TIMEOUT" gssh true; then
	check "running from slot B (partition 3)" gssh 'grep -q "^/dev/root /rom squashfs" /proc/mounts && [ "$(cat /var/run/headscale-os/slot)" = b ]'
	check "trial committed" wait_for "commit" 900 gssh 'grep -q committed /var/run/headscale-os/upgrade'
	check "users kept across the upgrade" wait_for "alice" 120 gssh 'u="$(headscale users list 2>&1)"; echo "$u"; echo "$u" | grep -q alice'
	check "a tampered bundle is refused" sh -c '! "$@" "headscale-os-upgrade --check /boot/smoketest/tampered.hsup" && "$@" "headscale-os-upgrade --check /boot/smoketest/tampered.hsup 2>&1 | grep -q \"signature invalid\""' _ "${SSH[@]}"

	# --- 4: broken upgrade -> rollback ---------------------------------------------------
	log "Scenario 4: broken upgrade, rolled back after the trial timeout"
	check "broken bundle installs into slot A" gssh 'headscale-os-upgrade --no-reboot /boot/smoketest/broken.hsup'
	gssh 'reboot' || true
	wait_reset "$WORK/serial-3b.log" 300 || qemu_stop
	L4="$WORK/serial-4.log"
	boot_card "$L4"
	check "trial of the broken version in slot A" [ "$BOOTED_SLOT" = a ]
	check "trial fails and rolls back" wait_reset "$L4" $((BOOT_TIMEOUT + 900))
	check "slot.txt selects slot B again" sh -c '[ "$(mtype -i "$1@@$2" ::/slot.txt | tr -d "\r")" = "os_prefix=slot-b/" ]' _ "$CARD" "$FAT_OFF"
	boot_card "$WORK/serial-4b.log"
	if wait_for "SSH after rollback" "$BOOT_TIMEOUT" gssh true; then
		check "back on slot B" gssh '[ "$(cat /var/run/headscale-os/slot)" = b ]'
		wait_for "headscale" 600 gssh "$HS_SERVING" || true
		check "database restored, users still there" wait_for "alice" 120 gssh 'headscale users list | grep -q alice'
		gssh 'poweroff' || true
		wait_reset "$WORK/serial-4b.log" 300 || qemu_stop
		check "result.txt on the card reports the rollback" sh -c 'mtype -i "$1@@$2" ::/headscale-os/upgrade/result.txt | grep -q "ROLLED BACK"' _ "$CARD" "$FAT_OFF"
	else
		failed "SSH after rollback"
		qemu_stop
	fi
else
	failed "boot slot B after the upgrade (booted: $BOOTED_SLOT)"
	qemu_stop
fi
fi # SMOKETEST_UPGRADE

echo
cat "$WORK/memory.txt" 2>/dev/null || true
[ "$fails" -eq 0 ] || die "$fails check(s) failed (logs: $WORK/serial-*.log)"
log "All checks passed"
