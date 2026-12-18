# Shared helpers for headscale-os's init scripts and tools (busybox ash).

# --- locations ------------------------------------------------------------------
# /boot            FAT32 partition "HEADSCALE" (p1): firmware, slots, user folder.
#                  Mounted READ-ONLY; writes go through hsos_fat_begin/end.
# /boot/headscale-os  the user folder (settings, upgrade/, backup/, restore/)
# /data            ext4 partition "HSDATA" (p4): headscale state, keys
HSOS_STATE=/var/run/headscale-os
HSOS_BOOT=/boot
HSOS_USER=$HSOS_BOOT/headscale-os
HSOS_DATA=/data
# normalised copy of $HSOS_USER/headscale-os.conf (no BOM, no CR), see hsos_normalize
HSOS_CONF=$HSOS_STATE/headscale-os.conf
HSOS_FAT_LOCK=/var/lock/headscale-os-fat.lock
# the files in the settings folder that make up the configuration, besides uci/
HSOS_SETTINGS="config.yaml headscale-os.conf authorized_keys policy.hujson"

HEADSCALE_OS_HS_DIR=/data/headscale
HEADSCALE_OS_HS_CONFIG=$HEADSCALE_OS_HS_DIR/config.yaml
HEADSCALE_OS_POLICY_FILE=$HEADSCALE_OS_HS_DIR/policy.hujson
HEADSCALE_OS_POLICY_TEMPLATE=/etc/headscale/policy.template.hujson
HEADSCALE_OS_HS_SOCKET=/var/run/headscale/headscale.sock
# Offline access to headscale's database. Only safe while headscale is NOT
# running. headscale 0.30 opens only a database that exists and has its own
# schema: see headscale_os_db_prepare.
HEADSCALE_OS_HS_OFFLINE="--bypass-server-and-access-database-directly --force"

# headscale_os_policy_mode [config]
# Prints headscale's policy mode from the config: "file" or "database".
# A missing setting means "file", headscale's default.
headscale_os_policy_mode() {
	local mode
	mode="$(awk '
		/^policy:/ { p = 1; next }
		p && /^[^[:space:]#]/ { exit }
		p && $1 == "mode:" { gsub(/["\047]/, "", $2); print $2; exit }
	' "${1:-$HEADSCALE_OS_HS_CONFIG}" 2>/dev/null)"
	echo "${mode:-file}"
}

# headscale_os_policy_in_db
# Exit 0 if the database holds a policy, 1 if it holds none, 2 on any other
# error (message on stdout), e.g. no database yet, or one that a new headscale
# has not migrated yet. headscale must not be running.
headscale_os_policy_in_db() {
	local out err=/tmp/headscale-os-policy-get.$$
	# shellcheck disable=SC2086
	if out="$(headscale --config "$HEADSCALE_OS_HS_CONFIG" policy get $HEADSCALE_OS_HS_OFFLINE 2>"$err")"; then
		rm -f "$err"
		# no policy: exit 0, nothing on stdout, a note on stderr
		echo "$out" | grep -q '[^[:space:]]' && return 0
		return 1
	fi
	grep -v '^warning: ' "$err"
	rm -f "$err"
	return 2
}

# headscale_os_policy_import <file>
# Stores <file> as it is (with its comments) as the policy in headscale's
# database, without a running server, so headscale never starts without a
# policy. The database must exist: headscale_os_db_prepare.
headscale_os_policy_import() {
	local out
	# shellcheck disable=SC2086
	out="$(headscale --config "$HEADSCALE_OS_HS_CONFIG" policy set "$1" $HEADSCALE_OS_HS_OFFLINE 2>&1)" || {
		echo "$out" | grep -v '^warning: '
		return 1
	}
	# the offline command ran as root and may have created database files
	chown -R headscale:headscale "$HEADSCALE_OS_HS_DIR"
}

# headscale_os_db_prepare
# Creates headscale's database, or migrates one of an older headscale, so the
# offline commands above can use it: headscale 0.30 no longer does either
# without a server. Runs "headscale serve" once, reachable from this machine
# only (random ports on 127.0.0.1 for HTTP and the embedded DERP server's STUN,
# its own unix socket, no ACME, no metrics), until it is healthy, then stops
# it. The DERP server stays as configured: without it, and without the network
# for derp.urls, headscale has no DERP region and does not start. Migrating a large database on
# a slow SD card takes minutes; waits at most 15. headscale must not be running.
# Messages on stdout; the server's log is $HSOS_STATE/headscale-db-prepare.log.
headscale_os_db_prepare() {
	local pid i=0 rc sock=$HSOS_STATE/headscale-db-prepare.sock log=$HSOS_STATE/headscale-db-prepare.log
	mkdir -p "$HSOS_STATE"
	rm -f "$sock"
	HEADSCALE_LISTEN_ADDR=127.0.0.1:0 HEADSCALE_UNIX_SOCKET="$sock" \
		HEADSCALE_TLS_ACME_HOSTNAME='""' HEADSCALE_DERP_SERVER_STUN_LISTEN_ADDR=127.0.0.1:0 \
		HEADSCALE_METRICS_LISTEN_ADDR='""' HEADSCALE_CHECK_UPDATES=false \
		headscale serve --config "$HEADSCALE_OS_HS_CONFIG" > "$log" 2>&1 &
	pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		if [ -S "$sock" ] && HEADSCALE_UNIX_SOCKET="$sock" \
			headscale --config "$HEADSCALE_OS_HS_CONFIG" debug health >/dev/null 2>&1; then
			kill -TERM "$pid"
			wait "$pid"
			rc=$?
			chown -R headscale:headscale "$HEADSCALE_OS_HS_DIR"
			[ $rc -eq 0 ] && return 0
			echo "headscale exited with $rc after preparing the database: $(grep -E ' (ERR|FTL) |^Error' "$log" | tail -n 1)"
			return 1
		fi
		if [ "$i" -ge 900 ]; then
			kill -TERM "$pid"
			wait "$pid"
			echo "the database was not ready after 15 minutes"
			return 1
		fi
		sleep 1
		i=$((i + 1))
	done
	wait "$pid"
	rc=$?
	chown -R headscale:headscale "$HEADSCALE_OS_HS_DIR"
	echo "headscale stopped with $rc: $(grep -vE ' (INF|DBG|TRC|WRN) ' "$log" | grep -v '^[[:space:]]*$' | tail -n 1)"
	return 1
}

# headscale_os_config_convert <src> <dst>
# Copies config.yaml <src> to <dst>, converting the keys that headscale 0.30
# removed or renamed (headscale 0.29 configs). Logs each change. Exit 0 if
# something was converted, 1 if not (<dst> is then an unchanged copy), 2 on
# an error.
headscale_os_config_convert() {
	local changes
	changes="$(/usr/libexec/headscale-os/config-migrate "$1" "$2.tmp")" || { rm -f "$2.tmp"; return 2; }
	mv -f "$2.tmp" "$2" || return 2
	[ -n "$changes" ] || return 1
	echo "$changes" | while read -r line; do
		logger -t headscale-os -p daemon.notice "config.yaml (headscale 0.29 keys): $line"
	done
	return 0
}

# hsos_config_update_fat
# Rewrites headscale-os/config.yaml on the SD card with the keys of headscale
# 0.30, if it still has keys of 0.29 and the converted file passes "headscale
# check config". The original is kept as headscale-os/config.yaml.bak-0.29.
# Not while an upgrade trial is pending: a rollback to 0.29 needs the old file.
hsos_config_update_fat() {
	local src="$HSOS_USER/config.yaml" tmp=/tmp/headscale-os-config.$$ out
	[ -f "$src" ] || return 0
	[ -f "$HSOS_DATA/upgrade/trial" ] && return 0
	hsos_normalize "$src" "$tmp.orig.yaml" || { rm -f "$tmp".*; return 1; }
	headscale_os_config_convert "$tmp.orig.yaml" "$tmp.yaml"
	case $? in
		1) rm -f "$tmp".*; return 0 ;;
		2) rm -f "$tmp".*; return 1 ;;
	esac
	if ! out="$(headscale check config "$tmp.yaml" 2>&1)"; then
		logger -t headscale-os -p daemon.warn "headscale-os/config.yaml not converted on the SD card: $(echo "$out" | grep -v '^warning: ' | grep -v '^[[:space:]]*$' | head -n 1)"
		rm -f "$tmp".*
		return 1
	fi
	if [ ! -f "$HSOS_USER/config.yaml.bak-0.29" ]; then
		hsos_fat_put "$src" headscale-os/config.yaml.bak-0.29 || { rm -f "$tmp".*; return 1; }
	fi
	hsos_fat_put "$tmp.yaml" headscale-os/config.yaml || { rm -f "$tmp".*; return 1; }
	rm -f "$tmp".*
	hsos_msg headscale-os notice "headscale-os/config.yaml converted to the keys of headscale 0.30 (the old file is headscale-os/config.yaml.bak-0.29)"
}

# --- messages -------------------------------------------------------------------
# hsos_msg <tag> <level> <text>: syslog (daemon.<level>) and the console
hsos_msg() {
	logger -t "$1" -p "daemon.$2" "$3"
	echo "headscale-os: $3" > /dev/console 2>/dev/null
}

# hsos_cmdline_opt <name>: value of name=value on the kernel command line
hsos_cmdline_opt() {
	local opt
	for opt in $(cat /proc/cmdline); do
		case "$opt" in
			"$1="*) echo "${opt#*=}"; return 0 ;;
		esac
	done
	return 1
}

# --- files edited on Windows ------------------------------------------------------
# hsos_normalize <src> <dst>: copy without a UTF-8 BOM and without CR line
# endings (Notepad), so shell and YAML parsers see what the user meant.
hsos_normalize() {
	if [ "$(head -c 3 "$1")" = "$(printf '\357\273\277')" ]; then
		tail -c +4 "$1"
	else
		cat "$1"
	fi | tr -d '\r' > "$2"
}

# hsos_is_uci_file <file>: a UCI file in uci/ (no extension; README.txt is not one)
hsos_is_uci_file() {
	[ -f "$1" ] || return 1
	case "${1##*/}" in *[!a-z0-9_-]*) return 1 ;; esac
}

# hsos_conf_get <VAR>: value of VAR in headscale-os.conf (sourced in a subshell)
hsos_conf_get() {
	[ -f "$HSOS_CONF" ] || return 0
	(eval "$1="; . "$HSOS_CONF" >/dev/null 2>&1; eval "echo \"\$$1\"")
}

# --- writing to the FAT partition ----------------------------------------------------
# The FAT partition is mounted read-only, so a power cut can't leave it
# half-written. Writers hold a lock while it is read-write:
#   hsos_fat_begin || return; ...write...; hsos_fat_end
hsos_fat_begin() {
	mkdir -p "${HSOS_FAT_LOCK%/*}"
	lock "$HSOS_FAT_LOCK"
	if ! mount -o remount,rw "$HSOS_BOOT" 2>/dev/null; then
		lock -u "$HSOS_FAT_LOCK"
		return 1
	fi
}

hsos_fat_end() {
	local i=0
	sync
	# a writer that still has a file open keeps it rw: retry for a while
	until mount -o remount,ro "$HSOS_BOOT" 2>/dev/null; do
		i=$((i + 1))
		[ "$i" -ge 10 ] && { logger -t headscale-os -p daemon.warn "$HSOS_BOOT stays read-write (busy)"; break; }
		sleep 1
	done
	lock -u "$HSOS_FAT_LOCK"
}

# hsos_fat_put <src> <path below /boot>: replace a file on FAT (write + rename)
hsos_fat_put() {
	local dst="$HSOS_BOOT/$2" rc=0
	hsos_fat_begin || return 1
	mkdir -p "${dst%/*}" && cp "$1" "$dst.tmp" && sync && mv -f "$dst.tmp" "$dst" || rc=1
	rm -f "$dst.tmp"
	hsos_fat_end
	return $rc
}

# hsos_fat_mv <from> <to> (paths below /boot)
hsos_fat_mv() {
	local rc=0
	hsos_fat_begin || return 1
	mv -f "$HSOS_BOOT/$1" "$HSOS_BOOT/$2" || rc=1
	hsos_fat_end
	return $rc
}

# --- disk and slots ------------------------------------------------------------------
# hsos_part <disk> <n>: partition device name, e.g. mmcblk0 2 -> mmcblk0p2, sda 2 -> sda2
hsos_part() {
	case "$1" in
		*[0-9]) echo "${1}p$2" ;;
		*) echo "$1$2" ;;
	esac
}

# set by headscale-os-storage at boot
hsos_disk() { cat "$HSOS_STATE/disk" 2>/dev/null; }         # e.g. mmcblk0
# hsos_headscale_pids: PIDs of the headscale server ("headscale serve"), not of
# CLI calls such as "headscale version", the ujail wrapper or the init script:
# "#!/bin/sh /etc/rc.common" scripts run with the process name of their file,
# so a bare "pidof headscale" matches /etc/init.d/headscale itself.
hsos_headscale_pids() {
	local p
	for p in $(pidof headscale); do
		[ "$(readlink "/proc/$p/exe" 2>/dev/null)" = /usr/bin/headscale ] || continue
		[ "$(tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | sed -n 2p)" = serve ] && echo "$p"
	done
}
hsos_headscale_running() { [ -n "$(hsos_headscale_pids)" ]; }

# hsos_upgrade_bundle: the newest *.hsup (any case) in headscale-os/upgrade/
hsos_upgrade_bundle() {
	local f last=""
	for f in "$HSOS_USER"/upgrade/*.[hH][sS][uU][pP]; do
		[ -f "$f" ] && last="$f"
	done
	[ -n "$last" ] && echo "$last"
}

# hsos_problems <lines>: warnings and errors from the newest <lines> log lines.
# headscale logs everything to stderr, which procd records as daemon.err: its
# own level (INF, DBG, TRC) decides instead.
hsos_problems() {
	logread -l "$1" 2>/dev/null |
		grep -E ' [a-z]+\.(warn|err|crit|alert|emerg) ' |
		grep -vE ' headscale\[[0-9]+\]: [0-9T:.-]+Z (INF|DBG|TRC) '
}

hsos_slot() { cat "$HSOS_STATE/slot" 2>/dev/null; }         # a or b (running)
hsos_diskid() { cat "$HSOS_STATE/diskid" 2>/dev/null; }     # MBR disk id (PARTUUID prefix)
hsos_other_slot() { [ "$(hsos_slot)" = a ] && echo b || echo a; }
# hsos_slot_partnr <a|b>
hsos_slot_partnr() { [ "$1" = a ] && echo 2 || echo 3; }

# hsos_is_wired <netdev>: an Ethernet device that is not WiFi, a tunnel or a bridge
hsos_is_wired() {
	local d="/sys/class/net/$1"
	[ "$(cat "$d/type" 2>/dev/null)" = 1 ] || return 1
	[ -e "$d/wireless" ] || [ -e "$d/phy80211" ] || [ -e "$d/bridge" ] && return 1
	case "$1" in lo|wg*|br-*|veth*|dummy*) return 1 ;; esac
	return 0
}
