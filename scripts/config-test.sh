#!/usr/bin/env bash
# Test of headscale's config and database handling in a built image, without a board:
#   config-test.sh [target]      (in the build container, scripts/docker-build.sh --run)
# Runs the image's own headscale and scripts (proot + qemu-user):
#   - the config template, and the conversion of configs written for headscale 0.29
#   - the first start on a new card: database created, policy imported with its comments
#   - the first start after an upgrade from headscale 0.29: its database (made by the
#     newest 0.29.x, downloaded) migrated, the policy kept
. "$(dirname "$0")/lib.sh"
load_target "${1:-bcm2710}"
W="$(mktemp -d)"; R="$W/rootfs"
trap 'rm -rf "$W"' EXIT
fails=0
t() { eval "$1"; }   # check "description" t '<shell condition>'
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$d"; else printf '  \033[31mFAIL\033[0m %s\n' "$d"; fails=$((fails + 1)); fi; }

tar -xOf "$REPO_ROOT/out/$TARGET/headscale-os-pi-$TARGET.hsup" rootfs.sqfs > "$W/rootfs.sqfs"
unsquashfs -q -n -no-xattrs -d "$R" "$W/rootfs.sqfs" >/dev/null 2>&1 || true   # device nodes need root
mkdir -p "$R/tmp/run/headscale-os" "$R/tmp/lock" "$R/data/headscale" "$R/boot/headscale-os" "$R/t"
HS=/data/headscale
# the account the device creates at boot (uci-defaults)
grep -q '^headscale:' "$R/etc/group" || echo 'headscale:x:900:' >> "$R/etc/group"
grep -q '^headscale:' "$R/etc/passwd" || echo 'headscale:x:900:900:headscale:/var/run/headscale:/bin/false' >> "$R/etc/passwd"
rel() { sed -n "s/^$1=//p" "$R/etc/headscale-os-release" | tr -d '"'; }
dev() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin TZ=UTC /bin/sh -c "$1"; }
migrate() { dev "/usr/libexec/headscale-os/config-migrate $1 $2"; }
# the init script's policy preparation, as at a start of headscale
prepare() { dev '. /etc/init.d/headscale; prepare_policy_db' > "$W/out" 2>&1; }
policy() { dev ". /lib/functions/headscale-os.sh; headscale --config $HS/config.yaml policy get \$HEADSCALE_OS_HS_OFFLINE 2>/dev/null"; }

echo "config"
sed 's/CHANGE-ME/test/g' "$R/etc/headscale/config.template.yaml" > "$R$HS/config.yaml"
check "the template passes headscale check config" dev "headscale check config $HS/config.yaml"
check "the converter leaves the template as it is" t 'migrate $HS/config.yaml /t/same.yaml && cmp "$R$HS/config.yaml" "$R/t/same.yaml"'
sed 's/CHANGE-ME/test/g' "$REPO_ROOT/scripts/testdata/config-headscale-0.29.yaml" > "$R/t/old.yaml"
check "the config of headscale-os-pi 0.29 is refused as it is" t '! dev "headscale check config /t/old.yaml"'
check "converted, it passes headscale check config" t 'migrate /t/old.yaml /t/new.yaml && dev "headscale check config /t/new.yaml"'
check "converted, it is the template without the comments" \
	t 'diff <(grep -v "^ *#" "$R/t/new.yaml") <(grep -v "^ *#" "$R$HS/config.yaml")'
check "converting again changes nothing" t 'migrate /t/new.yaml /t/new2.yaml && cmp "$R/t/new.yaml" "$R/t/new2.yaml"'
# every other key the converter knows, indented by 4
cat > "$R/t/other.yaml" <<'EOF'
server_url: https://hs.example.org
metrics_enabled: true
derp:
    server:
        enabled: true
        region_id: 999
        stun:
            enabled: true
        stun_listen_addr: 0.0.0.0:3478
        private_key_path: /t/derp.key
        automatically_add_embedded_derp_region: true
    auto_update_enabled: false
    update_frequency: 24h
disable_check_updates: false
database:
    gorm:
        prepare_stmt: true
tls_cert_path: /t/tls.crt
tls_key_path: "/t/tls.key"
tls_letsencrypt_hostname: ""
oidc:
    issuer: https://sso.example.org
    client_id: headscale
    client_secret_path: /t/oidc-secret
    allowed_users:
        - alice@example.org
    email_verified_required: false
    only_start_if_oidc_is_available: false
tuning:
    notifier_send_timeout: 800ms
EOF
migrate /t/other.yaml /t/other-new.yaml > "$W/out" 2>&1 || true
check "all removed and renamed keys converted" t 'dev "headscale check config /t/other-new.yaml"'
check "derp refresh off, check_updates on, client secret from the file" t 'grep -qx "    refresh_interval: 0" "$R/t/other-new.yaml" && grep -qx "check_updates: true" "$R/t/other-new.yaml" && grep -qx "    client_secret: \"file:/t/oidc-secret\"" "$R/t/other-new.yaml"'

echo "a new card"
rm -rf "${R:?}$HS" && mkdir -p "$R$HS"
cp "$R/t/new.yaml" "$R$HS/config.yaml"
printf '// config-test-comment\n{ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] }\n' > "$R$HS/policy.hujson"
check "first start: database created, policy imported" prepare
check "the policy is stored with its comments" t 'policy | grep -q config-test-comment'
check "policy.hujson is renamed to policy.hujson.imported" t '[ ! -e "$R$HS/policy.hujson" ] && [ -f "$R$HS/policy.hujson.imported" ]'
check "the next start keeps it" t 'prepare && policy | grep -q config-test-comment'
check "the local run that made the database is gone" t '! pgrep -f "headscale serve" && [ ! -e "$R/tmp/run/headscale-os/headscale-db-prepare.sock" ]'

echo "upgrade from headscale 0.29"
hs29="$(HEADSCALE_SERIES=0.29 "$REPO_ROOT/scripts/resolve-versions.sh" "$(rel OPENWRT_VERSION)" latest | sed -n 's/^HEADSCALE_VERSION=//p')"
"$REPO_ROOT/scripts/fetch-headscale.sh" "$hs29" arm64 "$R/t/headscale-0.29" 2>/dev/null
rm -rf "${R:?}$HS" && mkdir -p "$R$HS"
printf '// made by headscale 0.29\n{ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] }\n' > "$R/t/p29.hujson"
check "headscale $hs29 makes a database with a policy" \
	dev "/t/headscale-0.29 -c /t/old.yaml policy set -f /t/p29.hujson --bypass-grpc-and-access-database-directly --force"
cp "$R/t/new.yaml" "$R$HS/config.yaml"
check "first start of headscale $(rel HEADSCALE_VERSION) on it: migrated" prepare
check "the policy of headscale 0.29 is kept, nothing imported" t 'policy | grep -q "\"acls\"" && [ ! -e "$R$HS/policy.hujson.imported" ]'
check "the migrated database is used by the offline commands" t 'dev ". /lib/functions/headscale-os.sh; headscale_os_policy_in_db"'

if [ "$fails" -gt 0 ]; then
	echo "--- last output:"; cat "$W/out"
	tail -n 20 "$R/tmp/run/headscale-os/headscale-db-prepare.log" 2>/dev/null
	die "$fails config test(s) failed"
fi
log "config test passed"
