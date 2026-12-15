#!/usr/bin/env bash
# WireGuard settings test of a built image, without a board:
#   wireguard-test.sh [target]      (in the build container, scripts/docker-build.sh --run)
# Runs the image's own settings code, uci and wg (proot + qemu-user) with client and server
# settings and checks the resulting OpenWrt configuration. A real handshake needs the
# kernel: see qemu-smoketest.sh.
. "$(dirname "$0")/lib.sh"
load_target "${1:-bcm2710}"
W="$(mktemp -d)"; R="$W/rootfs"
trap 'rm -rf "$W"' EXIT
fails=0
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$d"; else printf '  \033[31mFAIL\033[0m %s\n' "$d"; fails=$((fails + 1)); fi; }

tar -xOf "$REPO_ROOT/out/$TARGET/headscale-os-pi-$TARGET.hsup" rootfs.sqfs > "$W/rootfs.sqfs"
unsquashfs -q -n -no-xattrs -d "$R" "$W/rootfs.sqfs" >/dev/null 2>&1 || true   # device nodes need root
mkdir -p "$R/tmp/run" "$R/tmp/lock" "$R/t" "$R/data"
dev() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /bin/sh -c "$1"; }

cp -a "$R/etc/config" "$W/config"
cat > "$R/t/apply.sh" <<'X'
. /etc/init.d/headscale-os-data
mkdir -p "$STATE_DIR"; HSOS_CONF=/t/conf
msg() { echo "$1: $2"; }
# what needs a running device
apply_netdev() { :; }
apply_net() { :; }
apply_ddns() { :; }
apply_console_root() { :; }
apply_conf
uci show network > /t/network
uci show firewall > /t/firewall
[ ! -f "$STATE_DIR/wireguard" ] || cp "$STATE_DIR/wireguard" /t/state
X
apply() { # settings on stdin, always from the image's pristine configuration
	{ echo 'SSH_ENABLE="1"'; cat; } > "$R/t/conf"
	rm -rf "$R/etc/config"; cp -a "$W/config" "$R/etc/config"
	touch "$R/etc/config/network" "$R/etc/config/firewall"
	echo "config rule 'ssh'" >> "$R/etc/config/firewall"
	rm -f "$R/t/state" "$R/t/network" "$R/t/firewall"
	dev 'sh /t/apply.sh' > "$W/apply.out" 2>&1
}
net() { grep -qF -- "$1" "$R/t/network"; }
fw() { grep -qF -- "$1" "$R/t/firewall"; }
state() { grep -qF -- "$1" "$R/t/state"; }
said() { grep -qF -- "$1" "$W/apply.out"; }
peers() { [ "$(grep -c '=wireguard_wg0$' "$R/t/network")" = "$1" ]; }
no() { ! "$@"; }
is_refused() { state "not configured: " && state "$1" && no net wg0 && no fw firewall.wg_in && no fw firewall.wg=; }
refused() { check "$1" is_refused "$2"; }   # refused <description> <reason in the status>

key() { dev 'wg genkey | wg pubkey'; }
K1="$(key)"; K2="$(key)"; K3="$(key)"
client() { cat <<X
WG_ENABLE="1"
WG_ADDRESS="10.99.0.2/32"
WG_PEER_PUBLIC_KEY="$K1"
WG_PEER_ENDPOINT="logs.example.com:51821"
WG_PEER_ALLOWED_IPS="10.99.0.1/32"
X
}
server() { cat <<X
WG_ENABLE="1"
WG_MODE="server"
WG_ADDRESS="10.99.0.1/24 fd99::1/64"
WG_SSH_ALLOW_FROM="any"
WG_PEER1_PUBLIC_KEY="$K1"
WG_PEER1_ALLOWED_IPS="10.99.0.2/32 fd99::2/128"
WG_PEER2_PUBLIC_KEY="$K2"
WG_PEER2_ALLOWED_IPS="10.99.0.3/32"
X
}

exec 2>&1   # log lines and results in order
log "Off"
server | sed '/ENABLE/d' | apply
check "off by default" eval 'no net wg0 && no fw firewall.wg_in && [ ! -s "$R/t/state" ]'
check "the peers' addresses are kept off the uplink" eval 'fw "dest_ip='"'10.99.0.2/32'"'" && fw "dest_ip='"'10.99.0.3/32'"'" && fw "dest_ip='"'fd99::2/128'"'"'

log "Client"
client | apply
check "client is the default mode" eval 'state "configured: peer logs.example.com:51821" && peers 1'
check "endpoint and keepalive are set" eval 'net "endpoint_host='"'logs.example.com'"'" && net "endpoint_port='"'51821'"'" && net "persistent_keepalive='"'25'"'"'
check "no port is opened" eval 'no fw firewall.wg_in && no net listen_port'
check "banIP keeps its port list" grep -q "ban_allowflag 'tcp 443 udp 3478'" "$R/etc/config/banip"
{ client; echo 'WG_MODE="client"'; server | grep PEER; } | apply
check "client ignores the server's peers" eval 'peers 1 && said "for WG_MODE=server - ignored"'
client | sed 's/_ENDPOINT=.*/_ENDPOINT=""/' | apply;       refused "missing endpoint is refused" WG_PEER_ENDPOINT
{ client; echo 'WG_MODE="sever"'; } | apply;               refused "unknown mode is refused" WG_MODE

log "Server"
server | apply
PRIV="$(cat "$R/data/wireguard/private.key")"
check "two peers, port 51820" eval 'state "configured: server on udp port 51820, 2 peer(s), SSH from any" && peers 2 && net "listen_port='"'51820'"'"'
check "no endpoint, no keepalive" eval 'no net endpoint_host && no net persistent_keepalive'
check "each peer has its key and addresses" eval 'net "public_key='"'$K1'"'" && net "public_key='"'$K2'"'" && net "allowed_ips='"'10.99.0.2/32' 'fd99::2/128'"'"'
check "the port is opened on the uplink" eval 'fw "firewall.wg_in.src='"'wan'"'" && fw "firewall.wg_in.proto='"'udp'"'" && fw "firewall.wg_in.dest_port='"'51820'"'" && fw "firewall.wg_in.target='"'ACCEPT'"'"'
check "the tunnel zone drops input and forwarding" eval 'fw "firewall.wg.input='"'DROP'"'" && fw "firewall.wg.forward='"'DROP'"'"'
check "banned sources still reach the port" grep -q "ban_allowflag 'tcp 443 udp 3478 51820'" "$R/etc/config/banip"
check "the private key is readable by root only" [ -z "$(find "$R/etc/config/network" "$R/data/wireguard/private.key" -perm /077)" ]
{ server; echo 'WG_LISTEN_PORT="4500"'; } | apply
check "another port" eval 'net "listen_port='"'4500'"'" && fw "firewall.wg_in.dest_port='"'4500'"'" && grep -q "3478 4500" "$R/etc/config/banip"'
check "the key stays the same" [ "$(cat "$R/data/wireguard/private.key")" = "$PRIV" ]
dev 'umask 077; wg genpsk > /data/wireguard/preshared2.key'
server | apply
check "preshared key of peer 2 only" eval 'net "wireguard_wg0[1].preshared_key='"'$(cat "$R/data/wireguard/preshared2.key")'"'" && [ "$(grep -c preshared_key "$R/t/network")" = 1 ]'
rm -f "$R/data/wireguard/preshared2.key"
{ server; client | grep PEER; } | apply
check "server ignores the client's peer" eval 'peers 2 && no net endpoint_host && said "for WG_MODE=client - ignored"'

log "Server: invalid settings"
# peer 3 is wrong: left out, the others keep working
bad() { { server; printf 'WG_PEER3_PUBLIC_KEY="%s"\nWG_PEER3_ALLOWED_IPS="%s"\n' "$2" "$3"; } | apply
	check "$1" left_out "$4"; }
left_out() { peers 2 && state "2 peer(s) (ignored, see log: 3)" && said "$1"; }
bad "a truncated key" "${K3%??}" 10.99.0.4/32 "not a WireGuard key"
bad "a key wg can't decode" "${K3%??}B=" 10.99.0.4/32 "not a WireGuard key"
bad "a key used twice" "$K1" 10.99.0.4/32 "already used"
bad "this box's own key" "$(cat "$R/data/wireguard/public.key")" 10.99.0.4/32 "own key"
bad "an address used twice" "$K3" 10.99.0.3/32 "already belongs"
bad "this box's own address" "$K3" 10.99.0.1/32 "own address"
bad "a default route" "$K3" 0.0.0.0/0 "must be prefixes"
bad "an address that is none" "$K3" 10.99.0.300/32 "must be prefixes"
bad "no address" "$K3" "" "must be prefixes"
server | grep -v PEER | apply;                             refused "no peers" WG_PEER1_PUBLIC_KEY
server | sed 's/_PUBLIC_KEY=.*/_PUBLIC_KEY="x"/' | apply;  refused "no valid peer" "no peer is valid"
{ server; echo 'WG_LISTEN_PORT="3478"'; } | apply;         refused "the STUN port" "WG_LISTEN_PORT 3478"
{ server; echo 'WG_LISTEN_PORT="70000"'; } | apply;        refused "an invalid port" "WG_LISTEN_PORT '70000'"

log "Server: connection log"
# the image's wg-peers with a simulated "wg show", uptime and log
mkdir -p "$R/t/bin"
printf '#!/bin/sh\ncat /t/dump\n' > "$R/t/bin/wg"
printf '#!/bin/sh\necho "$*" >> /t/log\n' > "$R/t/bin/logger"
chmod 755 "$R/t/bin/wg" "$R/t/bin/logger"
TXT="$R/tmp/run/headscale-os/wg-peers.txt"
poll() { # poll <uptime> <endpoint of peer 1> <its handshake>: sets LOG to the new log lines
	echo "$1.00 1.00" > "$W/uptime"
	printf 'PRIVATE\tpub\t51820\toff\n%s\tPSK\t%s\t10.99.0.2/32\t%s\t1\t1\toff\n%s\t(none)\t(none)\t10.99.0.3/32\t0\t0\t0\toff\n' \
		"$K1" "$2" "$3" "$K2" > "$R/t/dump"
	: > "$R/t/log"
	proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -b "$W/uptime:/proc/uptime" -w / \
		/bin/sh -c 'PATH=/t/bin:$PATH /usr/libexec/headscale-os/wg-peers' > "$W/apply.out" 2>&1
	LOG="$(cat "$R/t/log")"
}
logged() { [ "$(wc -l < "$R/t/log")" = 1 ] && [[ "$LOG" == *"$1"* ]]; }
quiet() { [ -z "$LOG" ]; }
txt() { grep -qF -- "$1" "$TXT"; }
server | apply
poll 100 "(none)" 0
check "nobody has connected" eval 'quiet && txt "peer 1 (10.99.0.2/32 fd99::2/128): not connected since boot"'
poll 130 203.0.113.7:41820 1700000000
check "a peer connects" eval 'logged "peer 1 (10.99.0.2/32 fd99::2/128) connected from 203.0.113.7:41820" && txt "connected from 203.0.113.7 since"'
check "the console counts it" grep -qx "1 of 2 connected" "$R/tmp/run/headscale-os/wg-peers.count"
check "the other peer is still away" txt "peer 2 (10.99.0.3/32): not connected since boot"
cp "$TXT" "$W/before"
poll 250 203.0.113.7:41999 1700000120
check "a new handshake or port changes nothing (no write to the card)" eval 'quiet && cmp "$TXT" "$W/before"'
poll 370 203.0.113.7:41999 1790000000
check "a clock jump is not a disconnect" quiet
poll 490 "[2001:db8::7]:5000" 1790000120
check "a new address is logged" eval 'logged "now connected from [2001:db8::7]:5000" && txt "connected from [2001:db8::7] since"'
poll 660 "[2001:db8::7]:5000" 1790000120
check "still connected after 170 s" quiet
poll 670 "[2001:db8::7]:5000" 1790000120
check "gone after 3 minutes" eval 'logged "peer 1 (10.99.0.2/32 fd99::2/128) gone, no handshake for 3 minutes" && txt "not connected, last handshake 2026-"'
poll 700 "[2001:db8::7]:5000" 1790000120
check "gone is logged once" quiet
poll 730 203.0.113.7:41820 1790000300
check "it connects again" logged "connected from 203.0.113.7:41820"
check "no keys in the status or the log" eval '! grep -rqE "PRIVATE|PSK" "$R/tmp/run/headscale-os" "$R/t/log"'
client | apply; poll 800 203.0.113.7:41820 1790000400
check "client mode: no connection log" eval 'quiet && [ ! -e "$TXT" ]'

echo
[ "$fails" -eq 0 ] || { cat "$W/apply.out"; die "$fails check(s) failed"; }
log "All checks passed ($TARGET)"
