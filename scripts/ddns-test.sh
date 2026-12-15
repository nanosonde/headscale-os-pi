#!/usr/bin/env bash
# Dynamic DNS test of a built image, without a board or the internet:
#   ddns-test.sh [target]      (in the build container, scripts/docker-build.sh --run)
# Runs the image's own settings code and ddns-scripts (proot + qemu-user) against a
# simulated provider: HTTPS with a test CA, and a DNS server that answers with what was sent.
. "$(dirname "$0")/lib.sh"
load_target "${1:-bcm2710}"
W="$(mktemp -d)"; R="$W/rootfs"
pids=""
trap 'kill $pids 2>/dev/null; rm -rf "$W"' EXIT
fails=0
t() { eval "$1"; }   # check "description" t '<shell condition>'
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$d"; else printf '  \033[31mFAIL\033[0m %s\n' "$d"; fails=$((fails + 1)); fi; }

tar -xOf "$REPO_ROOT/out/$TARGET/headscale-os-pi-$TARGET.hsup" rootfs.sqfs > "$W/rootfs.sqfs"
unsquashfs -q -n -no-xattrs -d "$R" "$W/rootfs.sqfs" >/dev/null 2>&1 || true   # device nodes need root
mkdir -p "$R/tmp/run" "$R/tmp/log" "$R/tmp/lock" "$R/t"
dev() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / /bin/sh -c "$1"; }

# --- the simulated provider ------------------------------------------------------------------
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test CA" -keyout "$W/ca.key" -out "$W/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=update.dedyn.io" -keyout "$W/srv.key" -out "$W/srv.csr" 2>/dev/null
printf 'subjectAltName=DNS:update.dedyn.io,DNS:checkipv4.dedyn.io\n' > "$W/ext"
openssl x509 -req -in "$W/srv.csr" -CA "$W/ca.crt" -CAkey "$W/ca.key" -CAcreateserial -days 2 -extfile "$W/ext" -out "$W/srv.crt" 2>/dev/null
cat > "$W/server.py" <<'PY'
import http.server, ipaddress, json, os, socketserver, ssl, struct, sys, threading, urllib.parse
W = sys.argv[1]; reg = {}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("Host", "").startswith("checkip"):   # what-is-my-address service: answers with W/webip
            b = open(W + "/webip", "rb").read()
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            return
        q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
        with open(W + "/requests", "a") as f: f.write(json.dumps(q) + "\n")
        if os.path.exists(W + "/ratelimit"):   # deSEC's answer to updates in quick succession
            b = b"<html><head><title>429 Too Many Requests</title></head></html>"
            self.send_response(429); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            return
        ok = not os.path.exists(W + "/reject")
        for k in ("myipv4", "myipv6", "ip"):
            if ok and q.get(k, "preserve") != "preserve":
                a = ipaddress.ip_address(q[k]); reg[a.version] = a.packed
        b = b"good" if ok else b"badauth"
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
class D(socketserver.BaseRequestHandler):
    def handle(self):
        d, s = self.request; e = d.index(b"\0", 12) + 5; t = struct.unpack("!H", d[e-4:e-2])[0]
        v = {1: 4, 28: 6}.get(t); a = reg.get(v)
        if d[12:19] == b"\x06router":   # router.*: the name copied with "dnscopy", from W/copy4 / W/copy6
            f = W + "/copy%s%s" % (v, "-alt" if self.server.server_address[0] == "127.0.0.2" else "")
            a = ipaddress.ip_address(open(f).read().strip()).packed if v and os.path.exists(f) else None
        r = d[:2] + b"\x81\x80" + struct.pack("!4H", 1, 1 if a else 0, 0, 0) + d[12:e]
        if a: r += b"\xc0\x0c" + struct.pack("!HHIH", t, 1, 1, len(a)) + a
        s.sendto(r, self.client_address)
socketserver.ThreadingUDPServer.allow_reuse_address = True
threading.Thread(target=socketserver.ThreadingUDPServer(("127.0.0.1", 53), D).serve_forever, daemon=True).start()
threading.Thread(target=socketserver.ThreadingUDPServer(("127.0.0.2", 53), D).serve_forever, daemon=True).start()   # DDNS_IP_DNS_SERVER_*
threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 8080), H).serve_forever, daemon=True).start()
h = http.server.ThreadingHTTPServer(("127.0.0.1", 443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(W + "/srv.crt", W + "/srv.key")
h.socket = c.wrap_socket(h.socket, server_side=True); h.serve_forever()
PY
python3 -I "$W/server.py" "$W" 2> "$W/server.log" & pids="$!"

# --- stand-ins for what only a running device has ------------------------------------------------
echo "127.0.0.1 localhost update.dedyn.io checkipv4.dedyn.io" > "$R/etc/hosts"
rm -f "$R/etc/resolv.conf" "$R/tmp/resolv.conf"; echo "nameserver 127.0.0.1" > "$R/etc/resolv.conf"
cat > "$R/lib/functions/network.sh" <<'X'
network_flush_cache() { :; }
network_get_ipaddrs() { eval "$1=\"$(cat /t/ip4)\""; }
network_get_ipaddrs6() { eval "$1=\"$(cat /t/ip6)\""; }
X
rm -f "$R/usr/bin/logger"; printf '#!/bin/sh\necho "$*" >> /t/syslog\n' > "$R/usr/bin/logger"; chmod 755 "$R/usr/bin/logger"
cat > "$R/t/apply.sh" <<'X'
. /etc/init.d/headscale-os-data
mkdir -p "$STATE_DIR"; HSOS_CONF=/t/conf
msg() { echo "$1: $2"; }
apply_ddns
X
sed -n '/^ddns_family()/,/^}/p;/^ddns()/,/^}/p' "$R/usr/libexec/headscale-os/statusd" > "$R/t/status.sh"
echo '. /lib/functions/headscale-os.sh; . /t/status.sh; ddns' > "$R/t/st.sh"
apply() { cat > "$R/t/conf"; rm -rf "$R/tmp/run/ddns" "$R/tmp/log/ddns"; : > "$R/t/syslog"; : > "$W/requests"; dev 'sh /t/apply.sh' > "$W/apply.out" 2>&1; }
status() { dev 'sh /t/st.sh'; }
update() { # update <4|6>: run the updater until it has sent, failed or waits for an address
	local i p l="$R/tmp/log/ddns/ipv$1.log"
	setsid proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / \
		/usr/lib/ddns/dynamic_dns_updater.sh -S "ipv$1" > "$W/upd.out" 2>&1 < /dev/null &
	p=$!
	for i in $(seq 1 240); do
		grep -qE 'Waiting [0-9]+ seconds|Transfer failed' "$l" 2>/dev/null && break
		[ -f "$R/tmp/run/ddns/ipv$1.waiting" ] && { sleep 2; break; }
		sleep 1
	done
	kill -9 -- "-$p" 2>/dev/null || true
	wait "$p" 2>/dev/null || true
}
# the updater got as far as its main loop: without this, "nothing sent" proves nothing
ran() { grep -q "Starting main loop" "$R/tmp/log/ddns/ipv$1.log"; }
req() { python3 -I -c 'import json,sys
import ipaddress
def n(v):
    try: return str(ipaddress.ip_address(v))
    except ValueError: return v
r=[{k:n(v) for k,v in json.loads(l).items()} for l in open(sys.argv[1])]
sys.exit(not (r and all(r[0].get(k)==v for k,v in (a.split("=",1) for a in sys.argv[2:]))))' "$W/requests" "$@"; }
PW='p$w "x" `&%+#/'"'"'!'
echo "93.184.216.34" > "$R/t/ip4"
echo "fd00::1 2a02:8071:1:2::253" > "$R/t/ip6"
host=test.dedyn.io
desec() { printf 'DDNS_ENABLE="1"\nDDNS_PROVIDER="desec.io"\nDDNS_HOSTNAME="%s"\nDDNS_PASSWORD="%s"\n' "$host" "${1:-tok-EN_123}"; }

exec 2>&1   # log lines and results in order
log "Off and invalid settings"
apply < /dev/null
check "off by default, no example services left" [ ! -s "$R/etc/config/ddns" ]
check "status: off" [ "$(status)" = off ]
bad() { check "$1" sh -c '! grep -q "config service" "$1" && grep -q "$2" "$3"' _ "$R/etc/config/ddns" "$2" "$W/apply.out"; }
desec | sed 's/desec.io"$/nosuch.example"/' | apply;             bad "unknown provider is refused" "DDNS_PROVIDER"
desec | sed '/HOSTNAME/d' | apply;                               bad "missing host name is refused" "DDNS_HOSTNAME"
desec | sed '/PASSWORD/d' | apply;                               bad "missing password is refused" "DDNS_PASSWORD"
desec 'a\\\\b' | apply;                                       bad "a backslash in the password is refused" "backslash"
{ desec; echo "DDNS_URL='https://x/\$(reboot)?[IP]'"; } | apply;  bad "shell characters in a URL are refused" "invalid"

log "deSEC"
desec | apply
check "IPv4 and IPv6 configured" sh -c '[ "$(grep -c "config service" "$1")" = 2 ]' _ "$R/etc/config/ddns"
check "settings with the password are readable by root only" [ "$(stat -c %a "$R/etc/config/ddns")" = 600 ]
update 4
check "certificate of an unknown CA: nothing is sent" t 'ran 4 && grep -q "Transfer failed" "$R/tmp/log/ddns/ipv4.log" && [ ! -s "$W/requests" ]'
check "status shows the failure" sh -c 'echo "$1" | grep -q "IPv4 FAILED"' _ "$(status)"
cat "$W/ca.crt" >> "$R/etc/ssl/certs/ca-certificates.crt"
{ desec | sed '/PASSWORD/d'; printf "DDNS_PASSWORD='%s'\n" "${PW//\'/\'\\\'\'}"; } | apply
update 4
check "IPv4 sent, login and special characters correct" req "username=$host" "password=$PW" "hostname=$host" myipv4=93.184.216.34 myipv6=preserve
check "the password is not in the system log" sh -c '! grep -qF "$1" "$2"' _ 'p$w' "$R/t/syslog"
check "the updater's log is readable by root only" [ "$(stat -c %a "$R/tmp/log/ddns")" = 700 ]
check "status: update sent" sh -c 'echo "$1" | grep -q "IPv4 update sent"' _ "$(status)"
: > "$W/requests"; update 6
check "IPv6 sent: the public address, not the ULA" req myipv6=2a02:8071:1:2::253 myipv4=preserve
check "the DNS answer is recognised" dev 'nslookup -type=a '$host' 127.0.0.1 | grep -q 93.184.216.34'
touch "$W/reject"; desec | apply; update 4; rm "$W/reject"
check "refused login: the token is not in the logs" t 'ran 4 && ! grep -rqF "tok-EN_123" "$R/tmp/log/ddns" "$R/t/syslog"'
check "refused login: status shows the failure" sh -c 'echo "$1" | grep -q "IPv4 FAILED"' _ "$(status)"
touch "$W/ratelimit"; desec | apply; update 4; rm "$W/ratelimit"
check "rate limit (429): status says so, not FAILED" sh -c 'echo "$1" | grep -q "IPv4 refused by the provider (too many requests)" && ! echo "$1" | grep -q FAILED' _ "$(status)"

log "Private addresses"
for a in 10.0.0.5 192.168.1.2 172.20.0.1 100.64.3.4; do
	echo "$a" > "$R/t/ip4"; desec | apply; update 4
	check "$a is not published" t 'ran 4 && grep -q "$a" "$R/tmp/run/ddns/ipv4.waiting" && [ ! -s "$W/requests" ]'
done
check "status: waiting for a public address" sh -c 'echo "$1" | grep -q "IPv4 waiting for a public address"' _ "$(status)"
echo "93.184.216.34" > "$R/t/ip4"

log "Address from a web service (behind NAT)"
echo "10.0.0.5" > "$R/t/ip4"
{ desec; echo 'DDNS_IP_URL_IPV4="https://checkipv4.dedyn.io/"'; } | apply
check "interface is the default: no web service" t '! grep -q "dedyn.io/" "$R/etc/config/ddns" && grep -q "ignored" "$W/apply.out"'
{ desec; echo 'DDNS_IP_SOURCE_IPV4="nat"'; } | apply
check "unknown source: the interface is used" t 'grep -q "DDNS_IP_SOURCE_IPV4" "$W/apply.out" && grep -q "config service" "$R/etc/config/ddns" && ! grep -q "dedyn.io/" "$R/etc/config/ddns"'
{ desec; echo 'DDNS_IP_SOURCE_IPV4="web"'; echo "DDNS_IP_URL_IPV4='https://x/\$(reboot)'"; } | apply; bad "shell characters in DDNS_IP_URL_IPV4 are refused" "DDNS_IP_URL_IPV4"
echo "93.184.216.99" > "$W/webip"
{ desec; echo 'DDNS_IP_SOURCE_IPV4="web"'; } | apply
check "web: deSEC's service by default, for IPv4 only" t 'grep -q "ddns-ip 4 .*https://checkipv4.dedyn.io/" "$R/etc/config/ddns" && ! grep -q "checkipv6" "$R/etc/config/ddns"'
update 4
check "web: the reported address is sent, not the interface's" req myipv4=93.184.216.99 myipv6=preserve
check "status names the web service" sh -c 'echo "$1" | grep -q "IPv4 address from https://checkipv4.dedyn.io/"' _ "$(status)"
printf '<html><body>Current IP Address: 93.184.216.77</body></html>\n' > "$W/webip"
{ desec; echo 'DDNS_IP_SOURCE_IPV4="web"'; echo 'DDNS_IP_URL_IPV4="http://checkipv4.dedyn.io:8080/checkip?a=1&b=[x]"'; } | apply
check "own service over http: a warning" grep -q "forged" "$W/apply.out"
update 4
check "own service: the address is found in an HTML answer" req myipv4=93.184.216.77
echo "192.168.178.20" > "$W/webip"; { desec; echo 'DDNS_IP_SOURCE_IPV4="web"'; } | apply; update 4
check "web: a private answer is not published" t 'ran 4 && grep -q "192.168.178.20 from https://checkipv4" "$R/tmp/run/ddns/ipv4.waiting" && [ ! -s "$W/requests" ]'
{ desec; echo 'DDNS_IP_SOURCE_IPV6="web"'; } | apply
check "web for IPv6 only: checkipv6.dedyn.io, IPv4 from the interface" t 'grep -q "ddns-ip 6 .*https://checkipv6.dedyn.io/" "$R/etc/config/ddns" && ! grep -q "checkipv4" "$R/etc/config/ddns"'

log "Address copied from another DNS name (behind NAT)"
dc() { desec; echo 'DDNS_IP_SOURCE_IPV4="dnscopy"'; if [ -n "${1-x}" ]; then echo "DDNS_IP_HOSTNAME_IPV4=\"${1-router.example.net}\""; fi; }
dc "" | apply;                bad "dnscopy without a name is refused" "DDNS_IP_HOSTNAME_IPV4"
dc 'router;reboot' | apply;  bad "an invalid name is refused" "DDNS_IP_HOSTNAME_IPV4"
dc 'Test.dedyn.io.' | apply; bad "its own name is refused" "DDNS_HOSTNAME itself"
echo "93.184.216.55" > "$W/copy4"
dc | apply
check "dnscopy: configured for IPv4 only" t 'grep -q "ddns-ip 4 .*dnscopy .*router.example.net" "$R/etc/config/ddns" && ! grep -q "ddns-ip 6 .*dnscopy" "$R/etc/config/ddns"'
update 4
check "dnscopy: the other name's address is sent" req myipv4=93.184.216.55 myipv6=preserve
check "status names the copied name" sh -c 'echo "$1" | grep -q "IPv4 address copied from router.example.net"' _ "$(status)"
echo "192.168.178.1" > "$W/copy4"; dc | apply; update 4
check "dnscopy: a private address is not published" t 'ran 4 && grep -q "192.168.178.1 from the DNS name router.example.net" "$R/tmp/run/ddns/ipv4.waiting" && [ ! -s "$W/requests" ]'
{ dc; echo 'DDNS_IP_DNS_SERVER_IPV4="127.0.0.2;reboot"'; } | apply; bad "an invalid DNS server is refused" "DDNS_IP_DNS_SERVER_IPV4"
echo "93.184.216.66" > "$W/copy4-alt"
{ dc; echo 'DDNS_IP_DNS_SERVER_IPV4="127.0.0.2"'; } | apply; update 4
check "dnscopy: the given DNS server is asked, not the Pi's own" req myipv4=93.184.216.66
check "status names the DNS server" sh -c 'echo "$1" | grep -q "copied from router.example.net (DNS server 127.0.0.2)"' _ "$(status)"
{ desec; echo 'DDNS_IP_DNS_SERVER_IPV4="127.0.0.2"'; } | apply
check "a DNS server without dnscopy: ignored" t 'grep -q "DDNS_IP_DNS_SERVER_IPV4 is set" "$W/apply.out" && ! grep -q dnscopy "$R/etc/config/ddns"'
{ desec; echo 'DDNS_IP_SOURCE_IPV6="dnscopy"'; echo 'DDNS_IP_HOSTNAME_IPV6="router.example.net"'; } | apply
check "dnscopy for IPv6: a warning" grep -q "own address" "$W/apply.out"
echo "2a02:8071:1:2::99" > "$W/copy6"; : > "$W/requests"; update 6
check "dnscopy for IPv6: the AAAA record is sent" req myipv6=2a02:8071:1:2::99 myipv4=preserve
echo "93.184.216.34" > "$R/t/ip4"

log "Other providers"
printf 'DDNS_ENABLE="1"\nDDNS_HOSTNAME="h.example.com"\nDDNS_USERNAME="me@example.com"\nDDNS_PASSWORD="k1"\nDDNS_URL="http://127.0.0.1:8080/u?user=[USERNAME]&key=[PASSWORD]&host=[DOMAIN]&ip=[IP]"\n' | apply
check "own URL: IPv4 only" sh -c '[ "$(grep -c "config service" "$1")" = 1 ]' _ "$R/etc/config/ddns"
update 4
check "own URL: request correct" req user=me@example.com key=k1 host=h.example.com ip=93.184.216.34
for p in cloudflare.com-v4 duckdns.org; do
	desec | sed "s/desec.io/$p/" | apply
	check "$p can be selected" grep -q "service_name '$p'" "$R/etc/config/ddns"
done
n="$(python3 -I - "$R" <<'PY'
import glob, json, os, sys
R = sys.argv[1]; n = 0; bad = []
for f in sorted(glob.glob(R + "/usr/share/ddns/default/*.json")):
    d = json.load(open(f)); urls = [d[k]["url"] for k in ("ipv4", "ipv6") if d.get(k, {}).get("url")]
    if urls and all(u.startswith("http") or os.path.isfile(R + "/usr/lib/ddns/" + u) for u in urls): n += 1
    else: bad.append(os.path.basename(f))
print(n if not bad else "0 " + " ".join(bad))
PY
)"
check "every provider has its update URL or script (${n:-0})" [ "${n%% *}" -ge 90 ]

echo
[ "$fails" -eq 0 ] || { tail -n 20 "$W/server.log" "$W/upd.out"; tail -n 25 "$R"/tmp/log/ddns/*.log; die "$fails check(s) failed"; }
log "All checks passed ($TARGET)"
