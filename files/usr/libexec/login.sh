#!/bin/sh
# headscale-os-pi console (replaces OpenWrt's /usr/libexec/login.sh).
#
# procd runs this on every console (inittab askconsole/askfirst): a read-only
# status screen with a small menu. No pager, no editor; input is only compared
# against fixed menu keys. "Root shell" opens a root shell without a password:
# the console is the trust boundary (anyone at it can edit the kernel command
# line), so a password would only pretend to protect it. Opening the shell is
# logged (auth.warn), so it reaches remote syslog.

[ -t 0 ] && {
	tty_dev=$(readlink /proc/self/fd/0)
	case "$tty_dev" in
		/dev/console|/dev/tty[0-9]*)
			export TERM=${TERM:-linux}
			;;
		/dev/*)
			export TERM=vt102
			;;
	esac
}

. /lib/functions/headscale-os.sh
STATE=/var/run/headscale-os

# --- one instance per terminal ------------------------------------------------
# /dev/console and the serial device can be the same terminal (askconsole and
# askfirst both run); two readers would split the keystrokes between them.
real_tty() {
	local t
	t="$(readlink /proc/self/fd/0)"
	[ "$t" = /dev/console ] && t="/dev/$(awk '{print $NF}' /sys/class/tty/console/active 2>/dev/null)"
	t="${t#/dev/}"
	echo "${t:-unknown}" | tr -c 'A-Za-z0-9\n' '_'
}
mkdir -p "$STATE"
lock="$STATE/console.$(real_tty).lock"
if ! mkdir "$lock" 2>/dev/null; then
	pid="$(cat "$lock/pid" 2>/dev/null)"
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		# another instance serves this terminal: stay out of its way
		while :; do sleep 3600; done
	fi
	rm -rf "$lock"
	mkdir "$lock" 2>/dev/null || { while :; do sleep 3600; done; }
fi
echo $$ > "$lock/pid"

trap '' INT QUIT TSTP

# --- helpers ------------------------------------------------------------------
COLS="$(stty size 2>/dev/null | awk '{print $2}')"
[ "${COLS:-0}" -ge 40 ] 2>/dev/null || COLS=100
cut_line() { cut -c1-"$COLS"; }
# headscale CLI calls must not hang the console
tmo() { if command -v timeout >/dev/null; then timeout 15 "$@"; else "$@"; fi; }

wait_enter() {
	printf '\n Press Enter to return. '
	read -r _ || sleep 1
}

iface_addrs() {
	# iface_addrs <interface>: its IPv4/IPv6 addresses
	ubus call "network.interface.$1" status 2>/dev/null |
		jsonfilter -e '@["ipv4-address"][*].address' -e '@["ipv6-address"][*].address' 2>/dev/null |
		tr '\n' ' '
}

power() {
	# vcgencmd get_throttled: bit 0 under-voltage now, 16 occurred since boot
	local v n
	v="$(vcgencmd get_throttled 2>/dev/null)"
	v="${v#*=}"
	case "$v" in 0x*) ;; *) echo "unknown"; return ;; esac
	n=$((v))
	if [ $((n & 1)) -ne 0 ]; then echo "UNDER-VOLTAGE (use a better power supply)"
	elif [ $((n & 4)) -ne 0 ]; then echo "throttled (too hot?)"
	elif [ $((n & 327680)) -ne 0 ]; then echo "ok (under-voltage/throttling occurred since boot)"
	else echo "ok"
	fi
}

status() {
	local v hs ip wg log mem
	[ -r /etc/headscale-os-release ] && . /etc/headscale-os-release
	printf '\033[H\033[2J'
	echo " headscale-os-pi console - $(cat /proc/sys/kernel/hostname) - $(date '+%Y-%m-%d %H:%M:%S %Z')"
	echo " headscale-os-pi ${HEADSCALE_OS_VERSION:-?} | OpenWrt ${OPENWRT_VERSION:-?} | headscale ${HEADSCALE_VERSION:-?}" | cut_line
	echo " uptime    : $(uptime | sed 's/^ *//')" | cut_line
	mem="$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 } END { printf "%d MiB used of %d MiB", (t - a) / 1024, t / 1024 }' /proc/meminfo)"
	echo " memory    : $mem, power $(power)" | cut_line
	echo
	echo " storage   : $(cat "$STATE/status" 2>/dev/null || echo unknown)" | cut_line
	echo " system    : slot $(cat "$STATE/slot" 2>/dev/null || echo ?)$(v="$(cat "$STATE/upgrade" 2>/dev/null)"; [ -n "$v" ] && echo " - $v")" | cut_line
	if hsos_headscale_running; then hs="running"; else hs="NOT running"; fi
	echo " headscale : $hs - $(cat "$STATE/headscale-status" 2>/dev/null || echo unknown)" | cut_line
	echo " time      : $(cat "$STATE/time-ok" 2>/dev/null || echo 'waiting for NTP')" | cut_line
	ip="$(iface_addrs wan)$(iface_addrs wan6)"
	echo " network   : $(cat "$STATE/uplink" 2>/dev/null || echo '?') - ${ip:-no address}" | cut_line
	echo " ssh       : $(cat "$STATE/ssh" 2>/dev/null || echo off)" | cut_line
	log="$(uci -q get system.@system[0].log_ip)"
	if [ -n "$log" ]; then
		log="on: $(uci -q get system.@system[0].log_proto) to $log port $(uci -q get system.@system[0].log_port)"
	fi
	echo " syslog    : ${log:-off (local only)}" | cut_line
	wg="$(cat "$STATE/wireguard" 2>/dev/null)"
	if [ -s "$STATE/wg-peers.count" ]; then
		wg="$(cat "$STATE/wg-peers.count"), $wg"
	elif [ -n "$wg" ]; then
		v="$(wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}' | sort -n | tail -n 1)"
		if [ "${v:-0}" -gt 0 ] 2>/dev/null; then
			wg="$wg, last handshake $(( $(date +%s) - v ))s ago"
		fi
	fi
	echo " wireguard : ${wg:-off}" | cut_line
	echo
	echo " recent warnings and errors:"
	v="$(hsos_problems 300 | tail -n 5)"
	if [ -n "$v" ]; then
		echo "$v" | sed 's/^[A-Z][a-z][a-z] \(.\{15\}\) [0-9]\{4\} /  \1 /' | cut_line
	else
		echo "  (none)"
	fi
	echo
	echo " [Enter] refresh   1 log   2 headscale nodes/users   3 reboot   4 power off   5 root shell"
	printf ' > '
}

show_log() {
	printf '\033[H\033[2J'
	echo " last 40 log messages (newest last):"
	echo
	logread -l 40 2>/dev/null | cut_line
	wait_enter
}

hs_table() {
	# hs_table "Col,Col,...": reprints a headscale CLI table with only the
	# named columns, in that order, in headscale's colours. headscale must
	# run with NO_COLOR=1: cut_line would cut its colour codes mid-sequence,
	# and the terminal would then swallow the following text. Here each line
	# is fitted to $COLS first and coloured afterwards, so no cut_line.
	# Continuation rows (empty first cell, e.g. a node's IPv6 address) are
	# merged into the row above. Text before the table (an error, a
	# warning) passes through unchanged.
	awk -v want="$1" -v cols="$COLS" '
	function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
	# fit: the part of s that still fits on the line, counted in "used"
	function fit(s) {
		if (used >= cols) return ""
		if (used + length(s) > cols) s = substr(s, 1, cols - used)
		used += length(s)
		return s
	}
	function paint(code, s) { return s == "" ? "" : E "[" code "m" s E "[0m" }
	BEGIN { E = sprintf("%c", 27) }
	!head && index($0, " | ") == 0 { print substr(" " $0, 1, cols); next }
	NF == 0 { next }
	{
		n = split($0, c, "|")
		for (i = 1; i <= n; i++) c[i] = trim(c[i])
		if (!head) {
			head = 1
			for (i = 1; i <= n; i++) idx[c[i]] = i
			nw = split(want, w, ",")
			for (j = 1; j <= nw; j++) cell[0, j] = w[j]
			next
		}
		if (c[1] != "" || rows == 0) rows++
		for (j = 1; j <= nw; j++) {
			if (!(w[j] in idx)) continue
			v = c[idx[w[j]]]
			if (v == "") continue
			cell[rows, j] = (cell[rows, j] == "" ? v : cell[rows, j] " " v)
		}
	}
	END {
		if (!head) exit
		for (j = 1; j <= nw; j++)
			for (r = 0; r <= rows; r++)
				if (length(cell[r, j]) > width[j]) width[j] = length(cell[r, j])
		for (r = 0; r <= rows; r++) {
			used = 0
			line = fit(" ")
			for (j = 1; j <= nw; j++) {
				v = cell[r, j]
				if (j < nw) v = sprintf("%-" width[j] "s", v)
				else sub(/ +$/, "", v)
				if (r == 0) code = "96"
				else if (v ~ /^online/) code = "32"
				else code = ""
				v = fit(v)
				line = line (code == "" ? v : paint(code, v))
				if (j < nw) line = line paint("90", fit(" | "))
			}
			print line
		}
		if (rows == 0) print " (none)"
	}'
}

show_headscale() {
	printf '\033[H\033[2J'
	if ! hsos_headscale_running; then
		echo " headscale is not running: $(cat "$STATE/headscale-status" 2>/dev/null)"
	else
		echo " users:"
		tmo env NO_COLOR=1 headscale users list 2>&1 |
			hs_table "ID,Username,Name,Email" | head -n 15
		echo
		echo " nodes:"
		tmo env NO_COLOR=1 headscale nodes list 2>&1 |
			hs_table "ID,Name,User,Connected,Last seen,IP addresses" | head -n 20
	fi
	wait_enter
}

confirm() {
	# confirm <word>: true if the user types <word>
	local a
	printf '\n Type "%s" to confirm, anything else to cancel: ' "$1"
	read -r a || return 1
	[ "$a" = "$1" ]
}

# --- main loop ------------------------------------------------------------------
# refresh every 15 s if this shell's read supports a timeout (EOF = 1, bad option = 2)
( read -r -t 1 _ </dev/null ) 2>/dev/null
if [ $? -le 1 ]; then refresh="-t 15"; else refresh=""; fi
while :; do
	status
	# shellcheck disable=SC2086
	if ! read -r $refresh choice; then
		# timeout (refresh) or end of input (avoid a busy loop)
		sleep 1
		continue
	fi
	case "$choice" in
		1) show_log ;;
		2) show_headscale ;;
		3) confirm reboot && { echo " rebooting..."; reboot; sleep 60; } ;;
		4) confirm poweroff && { echo " powering off..."; poweroff; sleep 60; } ;;
		5)
			logger -t headscale-os -p auth.warn "console root shell opened on $(real_tty)"
			printf '\033[H\033[2J root shell - "exit" returns to the status screen\n\n'
			# a child, not exec: the menu comes back as soon as the shell ends
			# (no waiting for procd's respawn); default signals inside the shell
			( trap - INT QUIT TSTP; exec /bin/ash --login )
			logger -t headscale-os -p auth.notice "console root shell closed on $(real_tty)"
			;;
	esac
done
