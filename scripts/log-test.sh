#!/usr/bin/env bash
# Test of the log kept in /data/log, without a board:
#   log-test.sh [target]      (in the build container, scripts/docker-build.sh --run)
# Runs the image's own logsaver and headscale-os-log (proot + qemu-user) with a simulated
# logread, so the log's content, the day and restarts can be controlled.
. "$(dirname "$0")/lib.sh"
load_target "${1:-bcm2710}"
W="$(mktemp -d)"; R="$W/rootfs"
daemon=""
trap '[ -z "$daemon" ] || kill -9 -- "-$daemon" 2>/dev/null; rm -rf "$W"' EXIT
fails=0
t() { eval "$1"; }   # check "description" t '<shell condition>'
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$d"; else printf '  \033[31mFAIL\033[0m %s\n' "$d"; fails=$((fails + 1)); fi; }

tar -xOf "$REPO_ROOT/out/$TARGET/headscale-os-pi-$TARGET.hsup" rootfs.sqfs > "$W/rootfs.sqfs"
unsquashfs -q -n -no-xattrs -d "$R" "$W/rootfs.sqfs" >/dev/null 2>&1 || true   # device nodes need root
STATE="$R/tmp/run/headscale-os"; L="$R/data/log"
mkdir -p "$STATE" "$R/data" "$R/t/bin"
E=(env PATH=/t/bin:/usr/sbin:/usr/bin:/sbin:/bin TZ=UTC LOGSAVER_TICK=1)
dev() { proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / "${E[@]}" "$@"; }

# --- stand-ins: logread replays the whole "memory log" and follows it, like logd; the day is settable
printf '#!/bin/sh\necho $$ > /t/logread.pid\nexec tail -n +1 -f /t/ring\n' > "$R/t/bin/logread"
printf '#!/bin/sh\n[ "$*" = +%%Y-%%m-%%d ] && exec cat /t/day\nexec /bin/date "$@"\n' > "$R/t/bin/date"
chmod 755 "$R/t/bin/"*
TODAY="$(date -u +%Y-%m-%d)"; echo "$TODAY" > "$R/t/day"; : > "$R/t/ring"
n=0
add() { n=$((n + 1)); printf 'Wed Dec 16 05:%02d:%02d 2026 [1797400000.%03d] %s\n' $((n / 60)) $((n % 60)) "$n" "$*" >> "$R/t/ring"; }
req() { add "daemon.err headscale[3178]: 2026-12-16T05:49:39Z INF http request bytes=19 elapsed=0.03 method=$1 path=$2 proto=HTTP/2.0 remote=$3 status=$4"; }
start() { # start [NAME=value...]
	setsid proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / "${E[@]}" "$@" \
		/usr/libexec/headscale-os/logsaver > "$W/daemon.out" 2>&1 < /dev/null &
	daemon=$!
	wait_for t '[ -s "$STATE/log.pid" ]'
}
stop() { kill -TERM "$(cat "$STATE/log.pid")"; wait_for t '[ ! -f "$STATE/log.pid" ]'; wait "$daemon" 2>/dev/null || true; daemon=""; }
wait_for() { local i; for i in $(seq 1 60); do "$@" && return 0; sleep 0.5; done; return 1; }
count() { cat "$L"/*.log 2>/dev/null | grep -cF -- "$1" || true; }
fresh() { [ -z "$daemon" ] || stop; [ ! -d "$L" ] || find "$L" -type f -delete; find "$STATE" -type f -delete; : > "$R/t/ring"; echo "synchronised (NTP) at x" > "$STATE/time-ok"; echo "$TODAY" > "$R/t/day"; }

log "Shutdown order"
k() { ls "$R/etc/rc.d" | sed -n "s/^K\([0-9]*\)$1\$/\1/p"; }
check "stopped after headscale, before logd and the unmounting" t '[ "$(k headscale)" -lt "$(k headscale-os-log)" ] && [ "$(k headscale-os-log)" -lt "$(k log)" ] && [ "$(k headscale-os-log)" -lt "$(k umount)" ]'
check "the clock is saved before the unmounting" t '[ "$(k headscale-os-storage)" -lt "$(k umount)" ]'

log "Collecting and writing"
fresh
add "daemon.info test: from-before-the-start"
start
add "daemon.info test: ordinary-line"
sleep 4
check "ordinary lines wait in RAM" [ "$(count ordinary-line)" = 0 ]
add "daemon.warn test: a-warning"
check "a warning is written at once" wait_for t '[ "$(count a-warning)" = 1 ]'
check "lines from before the start are kept" [ "$(count from-before-the-start)" = 1 ]
check "the order is kept, the extra timestamp removed" t '[ "$(cut -d" " -f5- "$L/$TODAY.log" | xargs)" = "2026 daemon.info test: from-before-the-start 2026 daemon.info test: ordinary-line 2026 daemon.warn test: a-warning" ]'
add "authpriv.notice dropbear[9]: Pubkey auth succeeded for 'root' with ssh-ed25519 key SHA256:x from 192.0.2.1:5"
check "an SSH login is written at once" wait_for t '[ "$(count "auth succeeded")" = 1 ]'
add "daemon.info test: $(printf 'esc\033[31m')"
add "daemon.info test: searched-line"
sleep 3   # the simulated logread looks for new lines once a second
check "they are not written yet" [ "$(count searched-line)" = 0 ]
check "headscale-os-log finds lines that are still in RAM" t 'dev headscale-os-log SEARCHED | grep -q searched-line'
check "terminal escapes are removed" t '! grep -q "$(printf "\033")" "$L/$TODAY.log" && grep -q "esc?\[31m" "$L/$TODAY.log"'
check "folder and files are readable by root only" t '[ "$(stat -c %a "$L" "$L/$TODAY.log" | xargs)" = "700 600" ]'

log "Repeated requests"
for i in $(seq 1 50); do req GET /api/v1/node 192.0.2.1:$((40000 + i)) 200; done
for i in 1 2 3; do req GET /api/v1/node "[2001:db8::7]:$((40000 + i))" 200; done
for i in 1 2 3 4; do req GET /api/v1/node 198.51.100.9:$i 401; done
for i in 1 2; do req POST /api/v1/user 192.0.2.1:$i 200; done
add "daemon.err headscale[3178]: 2026-12-16T05:49:39Z INF http request bytes=1 elapsed=1 method=GET path=\"/x remote=192.0.2.1:1 status=200\" proto=HTTP/1.1 remote=203.0.113.5:9 status=200"
add "daemon.info test: last-before-stop"
sleep 2; stop
check "stopping writes everything" [ "$(count last-before-stop)" = 1 ]
check "50 requests: one line and a count" t '[ "$(count "path=/api/v1/node proto=HTTP/2.0 remote=192.0.2.1:")" = 1 ] && [ "$(count "192.0.2.1: 49 more successful GET /api/v1/node since ")" = 1 ]'
check "counted per address (IPv6)" t '[ "$(count "remote=[2001:db8::7]:")" = 1 ] && [ "$(count "[2001:db8::7]: 2 more successful GET")" = 1 ]'
check "failed requests are all kept" [ "$(count "status=401")" = 4 ]
check "changes through the API are all kept" [ "$(count "method=POST")" = 2 ]
check "a crafted path can't hide a request" [ "$(count "remote=203.0.113.5:9")" = 1 ]

log "Restarts"
start; add "daemon.warn test: after-restart"
check "a restart goes on with new lines" wait_for t '[ "$(count after-restart)" = 1 ]'
check "a restart doubles nothing" t '[ "$(count a-warning)" = 1 ] && [ "$(count "status=401")" = 4 ] && [ "$(count last-before-stop)" = 1 ]'
kill "$(cat "$R/t/logread.pid")"; add "daemon.warn test: after-logd-restart"
check "a restart of logd: nothing lost or doubled" t 'wait_for t "[ \"\$(count after-logd-restart)\" = 1 ]" && [ "$(count after-restart)" = 1 ]'

log "Interval, size and the clock"
fresh; start LOGSAVER_EVERY=3 LOGSAVER_REPEAT=4
add "daemon.info test: by-interval"
check "ordinary lines are written after the interval" wait_for t '[ "$(count by-interval)" = 1 ]'
req GET /a 192.0.2.1:1 200; req GET /a 192.0.2.1:2 200; req GET /a 192.0.2.1:3 200
check "the count is logged after the interval" wait_for t '[ "$(count "2 more successful GET /a")" = 1 ]'
fresh; rm "$STATE/time-ok"; echo 2026-01-01 > "$R/t/day"; start
if [ "$(cut -d. -f1 /proc/uptime)" -le 900 ]; then
	add "daemon.warn test: before-ntp"; sleep 3
	check "without the time, lines wait in RAM" [ "$(count before-ntp)" = 0 ]
else
	add "daemon.info test: before-ntp"; sleep 1
fi
echo "$TODAY" > "$R/t/day"; echo "synchronised (NTP) at x" > "$STATE/time-ok"; add "daemon.warn test: now"
check "lines from before the time sync end up in today's file" t 'wait_for grep -q now "$L/$TODAY.log" && grep -q before-ntp "$L/$TODAY.log"'

log "Days, retention and the size limit"
at() { date -u -d "$TODAY -$1 days" +%Y-%m-%d; }
fresh; at 1 > "$R/t/day"; start
add "daemon.warn test: day-one"; wait_for t '[ "$(count day-one)" = 1 ]' || true
add "daemon.info test: late-line"; sleep 2
echo "$TODAY" > "$R/t/day"
check "at midnight the old day is completed and compressed" t 'wait_for test -f "$L/$(at 1)-001.log.gz" && zcat "$L/$(at 1)-001.log.gz" | grep -q late-line && sleep 1 && [ ! -f "$L/$(at 1).log" ]'
stop
put() { echo "old-$1" | gzip > "$L/$(at "$1")-001.log.gz"; }
fresh; mkdir -p "$L"; for d in 1 89 91 400; do put $d; done
dev /usr/libexec/headscale-os/logsaver --maintain "$TODAY" 0
check "without NTP nothing is deleted by age" [ "$(ls "$L" | wc -l)" = 4 ]
dev /usr/libexec/headscale-os/logsaver --maintain "$TODAY" 1
check "90 days are kept by default" [ "$(ls "$L" | xargs)" = "$(at 89)-001.log.gz $(at 1)-001.log.gz" ]
echo 'LOG_KEEP_DAYS="30"' > "$STATE/headscale-os.conf"
dev /usr/libexec/headscale-os/logsaver --maintain "$TODAY" 1
check "LOG_KEEP_DAYS is used" [ "$(ls "$L" | xargs)" = "$(at 1)-001.log.gz" ]
echo part-two > "$L/$(at 1).log"; echo unfinished > "$L/part.tmp"; echo mine > "$L/notes.txt"
dev /usr/libexec/headscale-os/logsaver --maintain "$TODAY" 1
check "an existing part is not overwritten" t '[ "$(zcat "$L/$(at 1)-001.log.gz")" = old-1 ] && [ "$(zcat "$L/$(at 1)-002.log.gz")" = part-two ] && [ ! -f "$L/$(at 1).log" ]'
echo today-line > "$L/$TODAY.log"
check "headscale-os-log: all days in order" [ "$(dev headscale-os-log --since 7d | xargs)" = "old-1 part-two today-line" ]
check "headscale-os-log: today only by default" [ "$(dev headscale-os-log | xargs)" = "today-line" ]
check "headscale-os-log: bad --since is refused" t '! dev headscale-os-log --since yesterday'
for d in 20 10 5; do head -c 300000 /dev/urandom > "$L/$(at $d)-001.log.gz"; done
proot -0 -q qemu-aarch64 -r "$R" -b /proc -b /dev -w / "${E[@]}" LOGSAVER_MAX_KB=700 /usr/libexec/headscale-os/logsaver --maintain "$TODAY" 1
check "over the size limit the oldest go first, nothing else is touched" t '[ ! -f "$L/$(at 20)-001.log.gz" ] && [ -f "$L/$(at 10)-001.log.gz" ] && [ -f "$L/$(at 5)-001.log.gz" ] && [ -f "$L/$TODAY.log" ] && [ -f "$L/notes.txt" ]'
check "no error messages from the service" [ ! -s "$W/daemon.out" ]
cat "$W/daemon.out"

echo
[ "$fails" -eq 0 ] || die "$fails check(s) failed"
log "All log checks passed"
