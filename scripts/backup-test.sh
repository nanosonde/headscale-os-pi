#!/usr/bin/env bash
# Backup and restore test of a built image, without a board:
#   backup-test.sh [target]      (in the build container, scripts/docker-build.sh --run)
# Runs the image's own headscale-os-backup and the restore from headscale-os-storage
# (proot + qemu-user): a configured "old card" is backed up and restored onto a "new card".
. "$(dirname "$0")/lib.sh"
load_target "${1:-bcm2710}"
W="$(mktemp -d)"; R="$W/rootfs"
trap 'rm -rf "$W"' EXIT
fails=0
t() { eval "$1"; }   # check "description" t '<shell condition>'
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$d"; else printf '  \033[31mFAIL\033[0m %s\n' "$d"; fails=$((fails + 1)); fi; }

tar -xOf "$REPO_ROOT/out/$TARGET/headscale-os-pi-$TARGET.hsup" rootfs.sqfs > "$W/rootfs.sqfs"
unsquashfs -q -n -no-xattrs -d "$R" "$W/rootfs.sqfs" >/dev/null 2>&1 || true   # device nodes need root
mkdir -p "$R/tmp/run/headscale-os" "$R/tmp/lock" "$R/t/bin" "$R/data" "$R/boot"
STATE="$R/tmp/run/headscale-os"; U="$R/boot/headscale-os"; D="$R/data"
# stand-ins: no real partitions, so nothing to remount
printf '#!/bin/sh\nexit 0\n' > "$R/t/bin/mount"; chmod 755 "$R/t/bin/mount"
dev() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /usr/bin/env PATH=/t/bin:/usr/sbin:/usr/bin:/sbin:/bin TZ=UTC /bin/sh -c "$1"; }
backup() { dev "headscale-os-backup $*" > "$W/out" 2>&1; }
restore() { dev '. /etc/init.d/headscale-os-storage; restore_backup' > "$W/out" 2>&1; }
fresh_card() { # the data partition and settings folder of a freshly written card
	rm -rf "${R:?}/data" "${R:?}/boot"
	mkdir -p "$D/upgrade" "$U"/{upgrade,restore,backup,uci}
	cp "$R/etc/headscale-os/headscale-os.conf.template" "$U/headscale-os.conf"
	cp "$R/etc/headscale/config.template.yaml" "$U/config.yaml"
	cp "$R"/usr/share/headscale-os/fat/* "$U/"
	for d in upgrade restore backup uci; do cp "$R/usr/share/headscale-os/fat-dirs/$d.txt" "$U/$d/README.txt"; done
	: > "$STATE/storage-ok"
}
newest() { ls "$U"/backup/headscale-backup-*.tar.gz | tail -n 1; }
count() { ls "$U"/backup/headscale-backup-*.tar.gz 2>/dev/null | wc -l; }
users() { dev 'sqlite3 /data/headscale/db.sqlite "select group_concat(n) from u"'; }

log "A configured card"
fresh_card
printf '\357\273\277server_url: https://vpn.example.com\r\n' > "$U/config.yaml"
printf 'SSH_ENABLE="1"\r\nDDNS_PASSWORD="not-a-real-token"\r\n' > "$U/headscale-os.conf"
echo "ssh-ed25519 AAAA test" > "$U/authorized_keys"
echo '// my policy' > "$U/policy.hujson"
echo "config interface lan" > "$U/uci/network"
mkdir -p "$D/headscale/acme" "$D/headscale/my files" "$D/ssh" "$D/wireguard" "$D/log"
dev "sqlite3 /data/headscale/db.sqlite \"create table u(n); insert into u values ('alice')\""
echo noise > "$D/headscale/noise_private.key"; echo cert > "$D/headscale/acme/vpn.example.com+rsa"
echo extra > "$D/headscale/my files/extra records.json"; echo copy > "$D/headscale/config.yaml"
echo host > "$D/ssh/dropbear_ed25519_host_key"; echo wg > "$D/wireguard/private.key"
echo 00040123456789abcdef0123456789abcdef > "$D/duid"; echo log > "$D/log/2026-01-01.log"
chmod 600 "$D"/headscale/noise_private.key "$D"/ssh/* "$D"/wireguard/*
ln -s /etc/passwd "$D/headscale/link"
backup --auto || true; check "backup is written" [ "$(count)" = 1 ]
cat "$W/out"
[ "$(count)" = 1 ] || die "no backup to test with"
B="$W/backup.tar.gz"; cp "$(newest)" "$B"
tar -tzf "$B" | sed 's|^\./||; s|/$||' | sort > "$W/list"
for f in settings/config.yaml settings/headscale-os.conf settings/authorized_keys settings/policy.hujson settings/uci/network \
	headscale/db.sqlite headscale/noise_private.key headscale/acme/vpn.example.com+rsa "headscale/my files/extra records.json" \
	ssh/dropbear_ed25519_host_key wireguard/private.key duid backup-info.txt; do
	check "contains $f" grep -qxF "$f" "$W/list"
done
check "no log, link, copied config.yaml or README" t '! grep -qE "log|link|^headscale/config.yaml|README" "$W/list"'
check "backup-info.txt names the version" t 'tar -xOzf "$B" backup-info.txt | grep -q "^HEADSCALE_OS_VERSION=."'
check "nothing left behind" t '[ ! -e "$D/upgrade/backup.tmp" ] && [ ! -e "$D/upgrade/backup.tar.gz" ]'
backup --to /tmp/x.tar.gz || true
check "--to: readable by root only" [ "$(stat -c %a "$R/tmp/x.tar.gz")" = 600 ]

log "When a new backup is made"
sleep 1; backup --auto || true; check "not if nothing changed" [ "$(count)" = 1 ]
echo 'LOG_KEEP_DAYS="30"' >> "$U/headscale-os.conf"
sleep 1; backup --auto || true; check "after a changed setting" [ "$(count)" = 2 ]
dev "sqlite3 /data/headscale/db.sqlite \"insert into u values ('bob')\""
sleep 1; backup --auto || true; check "after a changed database" [ "$(count)" = 3 ]
first="$(ls "$U"/backup/*.tar.gz | head -n 1)"
sleep 1; backup || true; check "the newest 3 are kept" t '[ "$(count)" = 3 ] && [ ! -e "$first" ]'

log "Restore onto a new card: only the backup file is added"
O="$W/old"; mkdir "$O"; cp -a "$U" "$O/user"; cp -a "$D" "$O/data"
cp "$(newest)" "$B"; N=headscale-backup-test.tar.gz
fresh_card; mkdir -p "$D/headscale" "$D/ssh"; echo other > "$D/ssh/dropbear_ed25519_host_key"
cp "$B" "$U/restore/$N"; restore || true; cat "$W/out"
for f in config.yaml headscale-os.conf authorized_keys policy.hujson uci/network; do
	check "settings: $f, byte for byte" cmp "$O/user/$f" "$U/$f"
done
check "database" [ "$(users)" = alice,bob ]
check "keys and certificates" t 'diff -r "$O/data/headscale/acme" "$D/headscale/acme" && cmp "$O/data/headscale/noise_private.key" "$D/headscale/noise_private.key"'
check "other files in /data/headscale" diff -r "$O/data/headscale/my files" "$D/headscale/my files"
check "SSH host keys replace the new card's" diff -r "$O/data/ssh" "$D/ssh"
check "WireGuard key, DHCP client ID" t 'diff -r "$O/data/wireguard" "$D/wireguard" && cmp "$O/data/duid" "$D/duid"'
check "private keys stay private" [ -z "$(find "$D/ssh" "$D/wireguard" "$D/headscale/noise_private.key" -type f -perm /077)" ]
check "backup renamed, result.txt written" t '[ -f "$U/restore/$N.restored" ] && [ ! -f "$U/restore/$N" ] && grep -q "^restored the backup" "$U/restore/result.txt"'
check "result.txt lists the settings and no secrets" t 'grep -q "config.yaml headscale-os.conf authorized_keys policy.hujson uci/network" "$U/restore/result.txt" && ! grep -q not-a-real "$U/restore/result.txt"'
check "nothing left behind" [ ! -e "$D/restore.tmp" ]

log "Special cases"
cp "$B" "$U/restore/$N"; echo changed > "$U/config.yaml"; restore || true
check "with a database: nothing is restored" t '[ "$(cat "$U/config.yaml")" = changed ] && [ -f "$U/restore/$N" ] && grep -q "already has a database" "$U/restore/result.txt"'
fresh_card; cp "$B" "$U/restore/$N"; echo "server_url: https://new.example.com" > "$U/config.yaml"; restore || true
check "a file filled in on the new card wins, the others are restored" t 'grep -q new.example.com "$U/config.yaml" && cmp "$O/user/headscale-os.conf" "$U/headscale-os.conf" && grep -q "kept as they were on this card: config.yaml" "$U/restore/result.txt"'
fresh_card; cp "$B" "$U/restore/$N"; cp "$O/user/config.yaml" "$U/"; mkdir -p "$D/restore.tmp/headscale"; echo half > "$D/restore.tmp/headscale/db.sqlite"; restore || true
check "a restore that was interrupted starts again" t '[ -s "$D/headscale/noise_private.key" ] && [ "$(users)" = alice,bob ] && ! grep -q "kept as" "$U/restore/result.txt"'
V="$W/v1"; mkdir "$V"; tar -xzf "$B" -C "$V"; rm -r "$V/settings" "$V/duid" "$V/backup-info.txt"
pack() { fresh_card; tar -czf "$U/restore/$N" -C "$V" "$@"; }
pack headscale ssh wireguard; restore || true
check "a backup from an older version (no settings) is restored" t '[ -s "$D/headscale/db.sqlite" ] && grep -q CHANGE-ME "$U/config.yaml" && grep -q "settings from the backup: none" "$U/restore/result.txt"'
refused() { restore || true; [ ! -e "$D/headscale/db.sqlite" ] && grep -q ignored "$U/restore/result.txt" && grep -q CHANGE-ME "$U/config.yaml"; }
fresh_card; head -c $(($(stat -c %s "$B") * 9 / 10)) "$B" > "$U/restore/$N"; check "a cut-off file is refused" refused
pack ssh; check "an archive without a database is refused" refused
ln -s /etc "$V/headscale/evil"; pack headscale; check "an archive with a link is refused" refused; rm "$V/headscale/evil"
mkdir "$V/etc"; echo x > "$V/etc/x"; pack headscale etc; check "an archive with other folders is refused" refused
pack --transform 's|^ssh/|headscale/../../|' headscale ssh; check "an archive with .. is refused" refused

echo
[ "$fails" -eq 0 ] || die "$fails check(s) failed"
log "All backup checks passed"
