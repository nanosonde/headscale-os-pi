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
# Offline access to headscale's database. Only safe while headscale is NOT running.
HEADSCALE_OS_HS_OFFLINE="--bypass-grpc-and-access-database-directly --force"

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
# error (message on stdout). headscale must not be running.
headscale_os_policy_in_db() {
	local out
	# shellcheck disable=SC2086
	out="$(headscale --config "$HEADSCALE_OS_HS_CONFIG" policy get $HEADSCALE_OS_HS_OFFLINE 2>&1)" && return 0
	case "$out" in
		*"acl policy not found"*) return 1 ;;
	esac
	echo "$out"
	return 2
}

# headscale_os_policy_import <file>
# Stores <file> as the policy in headscale's database without a running
# server, so headscale never starts without a policy. headscale 0.29 drops
# HuJSON comments on this path; see headscale_os_policy_restore_comments.
headscale_os_policy_import() {
	local out
	# shellcheck disable=SC2086
	out="$(headscale --config "$HEADSCALE_OS_HS_CONFIG" policy set -f "$1" $HEADSCALE_OS_HS_OFFLINE 2>&1)" || {
		echo "$out"
		return 1
	}
	# the offline command ran as root and may have created database files
	chown -R headscale:headscale "$HEADSCALE_OS_HS_DIR"
}

# headscale_os_policy_restore_comments <file>
# Once headscale is up, sets the identical policy again over the local socket.
# That path stores the file verbatim, so its comments come back. The rules do
# not change. Waits up to 15 minutes for the server (the first start migrates
# the database, which takes minutes on a slow SD card); meant to run in the
# background.
headscale_os_policy_restore_comments() {
	local i=0
	while [ "$i" -lt 900 ]; do
		if [ -S "$HEADSCALE_OS_HS_SOCKET" ] &&
			headscale --config "$HEADSCALE_OS_HS_CONFIG" policy set -f "$1" >/dev/null 2>&1; then
			logger -t headscale -p daemon.notice "ACL policy stored with its comments from $1"
			return 0
		fi
		sleep 5
		i=$((i + 5))
	done
	logger -t headscale -p daemon.warn \
		"could not store the policy comments from $1 (the rules are imported, only the comments are missing)"
	return 1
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
