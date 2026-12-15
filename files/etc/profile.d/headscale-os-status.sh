# Show the appliance state on interactive login.
[ -t 0 ] || return 0 2>/dev/null
[ -r /etc/headscale-os-release ] && . /etc/headscale-os-release
echo " headscale-os-pi ${HEADSCALE_OS_VERSION:-?} | OpenWrt ${OPENWRT_VERSION:-?} | headscale ${HEADSCALE_VERSION:-?}"
echo " slot      : $(cat /var/run/headscale-os/slot 2>/dev/null || echo ?) - $(cat /var/run/headscale-os/upgrade 2>/dev/null || echo 'no upgrade pending')"
echo " storage   : $(cat /var/run/headscale-os/status 2>/dev/null || echo unknown)"
echo " network   : $(cat /var/run/headscale-os/uplink 2>/dev/null || echo unknown)"
echo " time      : $(cat /var/run/headscale-os/time-ok 2>/dev/null || echo 'waiting for NTP')"
echo " headscale : $(cat /var/run/headscale-os/headscale-status 2>/dev/null || echo unknown)"
echo " ssh       : $(cat /var/run/headscale-os/ssh 2>/dev/null || echo off)"
[ -f /var/run/headscale-os/data-ok ] && [ -r /lib/functions/headscale-os.sh ] && . /lib/functions/headscale-os.sh &&
	[ "$(headscale_os_policy_mode)" = file ] &&
	echo " ACL policy: file mode - run headscale-os-policy-to-db to manage it through the API"
if [ -s /var/run/headscale-os/wireguard ]; then
	echo " wireguard : $(cat /var/run/headscale-os/wireguard)"
	[ -s /var/run/headscale-os/wg-peers.txt ] && sed 's/^/             /' /var/run/headscale-os/wg-peers.txt
	hs="$(wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}' | sort -n | tail -n 1)"
	if [ "${hs:-0}" -gt 0 ] 2>/dev/null; then
		echo "             last handshake $(( $(date +%s) - hs ))s ago"
	else
		echo "             no handshake yet"
	fi
	unset hs
fi
[ -s /var/run/headscale-os/keymap ] && echo " keymap    : $(cat /var/run/headscale-os/keymap)"
echo " The system is read-only: changes outside /data are lost on reboot."
echo " Settings: headscale-os-edit config|conf|keys|policy   Upgrade: headscale-os-upgrade"
echo
