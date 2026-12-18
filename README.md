# headscale-os-pi

[![Build](https://github.com/nanosonde/headscale-os-pi/actions/workflows/build.yml/badge.svg?branch=headscale-0.30)](https://github.com/nanosonde/headscale-os-pi/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/nanosonde/headscale-os-pi?include_prereleases&label=release)](https://github.com/nanosonde/headscale-os-pi/releases)
[![License: MIT](https://img.shields.io/github/license/nanosonde/headscale-os-pi)](LICENSE)
[![headscale 0.30.x](https://img.shields.io/badge/headscale-0.30.x-4f46e5)](https://github.com/juanfont/headscale)
[![OpenWrt stable](https://img.shields.io/badge/OpenWrt-stable-00b5e2?logo=openwrt&logoColor=white)](https://openwrt.org/)
[![Raspberry Pi](https://img.shields.io/badge/Raspberry%20Pi-Zero%202%20W%20%7C%203%20%7C%204%20%7C%205-c51a4a?logo=raspberrypi&logoColor=white)](#supported-boards)

> [!WARNING]
> **Development branch `headscale-0.30`: not for production.** It adapts headscale-os-pi to the upcoming
> [headscale 0.30.x](https://github.com/juanfont/headscale/releases/tag/v0.30.0-alpha.1) series, which is still in
> pre-release (alpha). Builds of this branch use the newest 0.30 pre-release. No releases are made from it until
> headscale 0.30 is stable; then it is merged into `main`. For a device in use, take the releases from
> [`main`](https://github.com/nanosonde/headscale-os-pi/tree/main) (headscale 0.29.x).
> What changes with 0.30, and how to prepare for it: **[migration notes](MIGRATION-0.30.md)**.

> [!IMPORTANT]
> **This project is for Raspberry Pis only** (Zero 2 W, 3, 4 and 5).
> For a PC, server or virtual machine, use [headscale-os](https://github.com/nanosonde/headscale-os) instead.

An immutable, minimal [headscale](https://github.com/juanfont/headscale) appliance for the Raspberry Pi. Write the
SD card image, edit two files on the card from Windows, macOS or Linux, and power it on.

- **Immutable system.** The root filesystem is a read-only squashfs, mounted straight from the SD card, with a small
  tmpfs overlay for runtime changes. Every boot starts from the pristine image. Nothing is installed at runtime.
- **Minimal.** Built from the official [OpenWrt](https://openwrt.org) Image Builder (official kernel and packages,
  nothing compiled) and the official static headscale binary. No router services (no dnsmasq, odhcpd, LuCI, uhttpd,
  package manager). The radios are disabled.
- **Small memory footprint.** The system is not copied into RAM, `gpu_mem=16`, zram swap, and headscale runs with a
  Go soft memory limit (`GOMEMLIMIT`). Runs on the 512 MB Raspberry Pi Zero 2 W.
- **Settings on the FAT partition.** The `headscale-os/` folder on the card's first partition (`HEADSCALE`) holds
  the headscale config, appliance settings, SSH keys, full backups and a status report written by the Pi.
- **A/B upgrades with rollback.** Drop a signed `.hsup` bundle into `headscale-os/upgrade/` and reboot. The new
  version is installed into the other system slot and booted as a trial. If headscale does not come up healthy, the
  previous version and the database snapshot are restored automatically.
- **Hardened.** headscale runs in a procd jail as its own user, without capabilities. SSH is off by default and
  key-only when on. The firewall only opens 443/tcp (forwarded to headscale) and 3478/udp (STUN for the embedded DERP server).

> **Status:** early. In use on a Raspberry Pi Zero 2 W that is connected directly to the internet: upgrades over
> SSH into both slots, dynamic DNS, the Let's Encrypt certificate, clients and backups work there. Automatic rollback
> and restoring a backup are not yet verified on hardware, and the Pi 3, 4 and 5 images have not been tried on real
> boards. See [Hardware test checklist](#hardware-test-checklist).

## Supported boards

| Target | Boards | Uplink |
|---|---|---|
| `bcm2710` | Raspberry Pi **Zero 2 W**, 3B, 3B+, 3A+, CM3 | Zero 2 W / 3A+: USB Ethernet adapter. 3B/3B+: onboard Ethernet |
| `bcm2711` | Raspberry Pi 4B, 400, CM4 | onboard Ethernet (or a USB adapter) |
| `bcm2712` | Raspberry Pi 5, CM5 | onboard Ethernet (or a USB adapter) |

The network is **wired only**. WiFi and Bluetooth are switched off. On a Zero 2 W, connect a USB Ethernet adapter
to the micro-USB port labelled **USB** (not PWR) with an OTG cable or adapter. Adapters with these chips work:
CDC-ECM/NCM, ASIX AX88772/AX88179, Realtek RTL8152/RTL8153, SMSC LAN95xx, Microchip LAN78xx.

## Quick start

1. Download `headscale-os-pi-<target>.img.xz` for your board from the
   [releases](https://github.com/nanosonde/headscale-os-pi/releases).
2. Write it to an SD card (at least 2 GB):
   - **Raspberry Pi Imager:** *Choose OS* → *Use custom* → the `.img.xz` file. When asked about OS customisation,
     choose **No** (the image does not use it).
   - **balenaEtcher:** select the `.img.xz` file directly.
   - **Linux/macOS:** `xzcat headscale-os-pi-bcm2710.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress`
3. Re-insert the card. A drive called **HEADSCALE** appears. Open the `headscale-os` folder:
   - `config.yaml`: replace every `CHANGE-ME` (`server_url`, `tls.acme.hostname`, `tls.acme.email`,
     `dns.base_domain`). headscale does not start while a `CHANGE-ME` is left, or while the file has a key that
     headscale does not know (it checks the file strictly).
   - `headscale-os.conf`: optional. Everything is commented out; the defaults are DHCP on the wired uplink and
     SSH off.
   - `authorized_keys`: optional. Your SSH public key, if you enable SSH.
   - `policy.hujson`: optional ACL policy, imported on the first start.
4. **Windows** may ask whether to format the other partitions of the card. Always answer **Cancel**: they hold the
   system and headscale's data.
5. Eject the card, put it into the Pi, connect the network and power it on.

The first boot creates and formats the data partition (filling the rest of the card), which takes a minute or two.
headscale starts once the clock is set by NTP (the Pi has no battery-backed clock). Afterwards the console shows the
status, and `headscale-os/status.txt` on the card reports version, IP address, headscale state and recent problems.

The name in `server_url` must resolve to the Pi's public address, and 443/tcp must reach the Pi (Let's Encrypt uses
the TLS-ALPN-01 challenge on that port), as well as 3478/udp if you use the embedded DERP server:

- **Behind a router:** forward both ports to the Pi and give it a fixed address in the router. Allow them in the
  router's IPv6 firewall too, or publish no AAAA record.
- **Directly on a modem:** see [Connected directly to the internet](#connected-directly-to-the-internet).

### Add devices

On the Pi (console or SSH), create a user and a key that is valid for an hour and works once:

```sh
headscale users create alice
headscale auth keys create alice --expiry 1h
```

On the device (Tailscale 1.86 or newer):

```sh
tailscale up --login-server=https://headscale.example.com --auth-key=<key>
```

`headscale nodes list` shows it afterwards, and `headscale nodes set <node> --name new-name` renames it (a node is
named by its ID, name or tailnet IP). `headscale --help` and `man headscale` list every command.
`tailscale ping <other device>` tells whether two devices reach each other directly or through the relay (DERP).
The default policy lets all devices reach each other: set rules before you add other people's devices.

Management tools that use headscale's API need a key: `headscale api keys create` (valid for 90 days unless you set
`--expiry`). The API is reachable on 443/tcp like everything else, and the key gives full control.

## SD card layout

| Partition | Filesystem | Size | Content |
|---|---|---|---|
| 1 | FAT32 `HEADSCALE` | 256 MiB | Pi firmware, `config.txt`, `slot.txt`, `slot-a/`, `slot-b/` (kernel, device trees, cmdline) and the `headscale-os/` folder |
| 2 | squashfs | 256 MiB | system slot A |
| 3 | squashfs | 256 MiB | system slot B (empty until the first upgrade) |
| 4 | ext4 `HSDATA` | rest of the card | headscale database, keys, ACME certificates, SSH host keys; created on the first boot |

The FAT partition is mounted read-only on the Pi and only switched to read-write for a moment when the Pi writes to
it (status, backups, upgrade results). A power cut therefore rarely leaves it damaged, and it is checked at every
boot.

### The `headscale-os/` folder

```
README.txt          short how-to
headscale-os.conf   appliance settings (read at boot)
config.yaml         headscale configuration (copied to the data partition at every boot)
policy.hujson       optional initial ACL policy (renamed to policy.hujson.imported after import)
authorized_keys     SSH public keys for root
uci/                optional complete OpenWrt UCI files (network, firewall, system, ...)
upgrade/            drop a .hsup bundle here; upgrade/result.txt is written by the Pi
restore/            put a backup here before the first boot of a fresh card; restore/result.txt is written by the Pi
backup/             automatic full backups (contain SECRETS)
status.txt          written by the Pi
```

Files written with Notepad work: a UTF-8 byte order mark and Windows line endings are removed when they are read.

## Settings

All settings in `headscale-os.conf` are commented out and show their defaults. Remove the leading `# ` to use one,
then reboot. The most important ones:

| Setting | Default | Meaning |
|---|---|---|
| `NET_DEVICE` | `auto` | Uplink device. `auto`: the first wired device (`eth*`, `en*`, `usb*`); a USB adapter plugged in later or replaced is picked up. |
| `NET_IPV4`, `NET_IPV4_GATEWAY` | DHCP | Static IPv4 address with prefix length, and gateway |
| `NET_IPV6`, `NET_IPV6_GATEWAY` | SLAAC/DHCPv6 | Static IPv6 address(es), or `off` |
| `NET_DNS` | from DHCP | DNS servers |
| `SSH_ENABLE`, `SSH_ALLOW_FROM` | `0`, `any` | Key-only SSH for root, and the allowed sources |
| `SSH_BAN_TIME` | `24h` | How long sources of bot logins are blocked ([SSH bans](#ssh-bans); `0` = no bans) |
| `DDNS_*` | off | [Dynamic DNS](#dynamic-dns) |
| `TIME_WAIT` | `600` | Seconds to wait for NTP before headscale starts anyway (`0`, `forever`) |
| `NTP_SERVERS` | OpenWrt pool | Time servers |
| `HS_MEMLIMIT` | `auto` | headscale's soft memory limit: `auto` (35 % of RAM), `off`, or MiB |
| `BACKUP_INTERVAL`, `BACKUP_KEEP` | `24`, `3` | Hours between backups to `headscale-os/backup/` (`0` = off), and how many are kept |
| `UPGRADE_TRIAL_TIMEOUT` | `600` | Seconds a new version gets to become healthy before it is rolled back |
| `KEYMAP` | build default | Console keyboard layout |
| `LOG_KEEP_DAYS` | `90` | Days the [log](#log) is kept on the SD card (`0` = only in memory) |
| `LOG_ENABLE`, `LOG_IP`, `LOG_PORT`, `LOG_PROTO` | off | Remote syslog |
| `WG_*` | off | [WireGuard tunnel](#wireguard-tunnel), as client or server (for example to reach syslog or SSH) |

Files in `headscale-os/uci/` replace the matching OpenWrt configuration (`/etc/config/<name>`) entirely. The
settings above are applied on top.

Kernel command line options (in `slot-a/cmdline.txt` / `slot-b/cmdline.txt`): `headscale-os.netwait=<seconds>`
(how long `auto` waits for a wired device at boot, default 20) and `headscale-os.keymap=<layout>`.

### Connected directly to the internet

The Pi can be connected straight to a modem (or a bridged port of a router) without a router in front. It has its own
firewall: only 443/tcp, 3478/udp, ping, the necessary ICMPv6 and DHCP replies get in, 22/tcp if SSH is on,
and the port of the [WireGuard server](#wireguard-tunnel) if that is on.

- **Addresses** come from the provider by DHCP. An IPv6 address assigned by DHCPv6 is the only one used; without one,
  the Pi builds its own (SLAAC). It never requests an IPv6 prefix.
- **DNS:** use [dynamic DNS](#dynamic-dns) if the addresses can change. Make sure that `server_url`,
  `tls.acme.hostname` and `DDNS_HOSTNAME` are the same name.
- **No address?** Many cable modems serve only the first devices they see: restart the modem.
- **SSH** can be limited to fixed addresses with `SSH_ALLOW_FROM`. If your address changes, you are locked out until
  you edit the setting on the card.
  Sources of bot logins are blocked for a day anyway ([SSH bans](#ssh-bans)).
- **Scanners** will find the server within minutes, because certificates are listed publicly. Refused requests in
  headscale's log are normal.

### Dynamic DNS

For a Pi whose public addresses can change. OpenWrt's
[ddns-scripts](https://openwrt.org/docs/guide-user/services/ddns/client) enter its IPv4 and IPv6 address in the DNS
at boot and whenever they change. Example for [deSEC](https://desec.io) (`dedyn.io`):

```sh
DDNS_ENABLE="1"
DDNS_PROVIDER="desec.io"
DDNS_HOSTNAME="myname.dedyn.io"
DDNS_PASSWORD='the token'
```

- **Other providers:** set `DDNS_PROVIDER` to a name from the list below, and `DDNS_USERNAME` / `DDNS_PASSWORD` to
  the login or API token. Some also need `DDNS_DOMAIN`, `DDNS_PARAM_ENC` or `DDNS_PARAM_OPT`; see the ddns-scripts
  documentation.
- **Not in the list:** set `DDNS_URL` (IPv4) and/or `DDNS_URL_IPV6` to the provider's update URL. `[IP]`, `[DOMAIN]`,
  `[USERNAME]` and `[PASSWORD]` in it are replaced. For full control, put a complete `uci/ddns` file in the settings
  folder and leave `DDNS_ENABLE` off.
- **Private addresses are never published.** Behind a router the Pi only has a private IPv4 address, so it waits for
  a public one. (Its IPv6 address may be public there too, and is then published: use `DDNS_FAMILY`.)
- **Behind a router with NAT:** set `DDNS_IP_SOURCE_IPV4="web"`. A web service then reports the IPv4 address the Pi reaches
  the internet with: by default deSEC's `https://checkipv4.dedyn.io/`, or another one in `DDNS_IP_URL_IPV4`, such as
  `https://ipv4.icanhazip.com/` (any service whose answer contains the address; it is asked over IPv4 only, every
  10 minutes). The router must forward 443/tcp and 3478/udp to the Pi. `DDNS_IP_SOURCE_IPV6` and `DDNS_IP_URL_IPV6`
  (default `https://checkipv6.dedyn.io/`) do the same for IPv6, which normally needs no NAT: its default, `interface`
  (the Pi's own address), is right almost always.
- **Or copy another name:** if the router already keeps a name of its own up to date (MyFRITZ!, its provider's dynamic
  DNS, ...), set `DDNS_IP_SOURCE_IPV4="dnscopy"` and `DDNS_IP_HOSTNAME_IPV4` to that name: its IPv4 address (A record)
  is published, checked every 10 minutes. A change reaches the Pi once that name's DNS cache time (TTL) has run out,
  unless `DDNS_IP_DNS_SERVER_IPV4` names a DNS server to ask instead: the name's authoritative server (see
  `nslookup -type=ns`) answers without that delay. If the router answers its own name with its LAN address, nothing is
  published: set `DDNS_IP_DNS_SERVER_IPV4` or `NET_DNS` to a public server.
  (`DDNS_IP_SOURCE_IPV6="dnscopy"` with `DDNS_IP_HOSTNAME_IPV6` and `DDNS_IP_DNS_SERVER_IPV6` copies the AAAA record,
  but that is only right for a name that has the Pi's own IPv6 address.)
- The result is in `status.txt` (`dynamic dns`): `update sent`, and `ok` once the DNS shows the address (checked
  every 10 minutes). Details are in `/var/log/ddns/` on the Pi.
- After every boot, each family sends one update, even if the DNS is right. deSEC may refuse the second one
  seconds later (too many requests): `status.txt` then says so, and the next check 10 minutes later shows `ok`.
- Put the password in single quotes. It can't contain a backslash.
- The password is stored in plain text on the card. Use a token that can only change this one name, if your provider
  offers that.

<details>
<summary>Names for <code>DDNS_PROVIDER</code></summary>

`3322.org`, `afraid.org-basicauth`, `afraid.org-keyauth`, `afraid.org-v2-basic`, `afraid.org-v2-token`,
`aliyun.com`, `all-inkl.com`, `alviy.com`, `apertodns.com`, `apertodns.com-token`, `beget.com`, `bind-nsupdate`,
`blazingfast.io`, `changeip.com`, `cloudflare.com-v4`, `cloud.google.com-v1`, `core-networks.de`, `ddo.jp`,
`desec.io`, `dhis.org`, `digitalocean.com-v2`, `dnsever.com`, `dnsexit.com`, `dnshome.de`, `dnsimple.com-v2`,
`dnsmadeeasy.com`, `dnsomatic.com`, `dnspod.cn`, `dnspod.cn-v3`, `do.de`, `dondominio.com`, `duckdns.org`,
`duiadns.net`, `dy.fi`, `dyn.com`, `dyndns.it`, `dyndns.org`, `dynu.com`, `dynv6.com`, `easydns.com`,
`eurodns.com`, `freedns.42.pl`, `gandi.net`, `gandi.net-v2`, `godaddy.com-v1`, `goip.de`, `he.net`,
`hetzner.cloud`, `hosting.de`, `huaweicloud.com`, `infomaniak.com`, `inwx.de`, `ionos.com`, `ipnodns.ru`,
`ipv64.net`, `joker.com`, `loopia.se`, `luadns.com-v1`, `moniker.com`, `mydns.jp`, `myonlineportal.net`,
`mythic-beasts.com`, `mythic-beasts.com-v2`, `namecheap.com`, `namesilo.com-v1`, `netcup.com`, `netcup.com-v2`,
`njal.la`, `no-ip.com`, `no-ip.pl`, `nomadns.net`, `now-dns.com`, `ns1.com`, `nsupdate.info`, `one.com`,
`opendns.com`, `oray.com`, `ovh.com`, `pdns`, `porkbun.com-v3`, `regfish.de`, `route53-v1`, `scaleway.com`,
`schokokeks.org`, `selfhost.de`, `servercow.de`, `simply.com`, `sitelutions.com`, `spdyn.de`, `strato.com`,
`transip.nl`, `udmedia.de`, `variomedia.de`, `ydns.io`, `zoneedit.com`

</details>

### WireGuard tunnel

A tunnel that is independent of headscale, for example to reach SSH on the Pi without opening port 22, or to send the
log to a remote collector. `WG_MODE` selects who connects:

- **`client`** (default): the Pi connects to one peer (`WG_PEER_ENDPOINT`). No port is opened.
- **`server`**: the Pi waits for connections from any number of peers.

Example for a server with two peers, and SSH only through the tunnel:

```sh
WG_ENABLE="1"
WG_MODE="server"
WG_ADDRESS="10.99.0.1/24"
WG_PEER1_PUBLIC_KEY="the laptop's public key"
WG_PEER1_ALLOWED_IPS="10.99.0.2/32"
WG_PEER2_PUBLIC_KEY="the phone's public key"
WG_PEER2_ALLOWED_IPS="10.99.0.3/32"

SSH_ENABLE="1"
SSH_ALLOW_FROM="none"
WG_SSH_ALLOW_FROM="any"
```

On the laptop:

```ini
[Interface]
PrivateKey = <the laptop's private key>
Address = 10.99.0.2/32

[Peer]
PublicKey = <the Pi's public key>
Endpoint = headscale.example.com:51820
AllowedIPs = 10.99.0.1/32
PersistentKeepalive = 25
```

- **The Pi's key** is generated at the first start with `WG_ENABLE="1"`; `status.txt` shows the public key. It is part
  of the backups.
- **The port** is 51820/udp (`WG_LISTEN_PORT`). The Pi opens it in its own firewall; a router in front must forward it.
- **What peers reach:** only SSH, from the addresses in `WG_SSH_ALLOW_FROM`. The Pi does not answer pings through the
  tunnel, and it forwards nothing: neither between peers nor to its network. To check the connection, look at
  `status.txt`, the SSH login or `wg show`.
- **Connections are logged** in server mode: `headscale-os-log WireGuard` shows when a peer connected, from which
  address, and when it was gone. WireGuard has no disconnect: a peer without a handshake for 3 minutes counts as gone,
  also an idle one without `PersistentKeepalive`. Attempts with unknown keys are dropped silently.
- **The Pi can't call a peer** that has not connected yet. For syslog to a peer, that peer needs `PersistentKeepalive`.
- **An invalid peer** is left out and reported in the log; the others keep working.
- **Preshared keys** are optional: `/data/wireguard/preshared.key` (client) or `/data/wireguard/preshared1.key` for
  peer 1 and so on (server).
- The settings of the other mode are ignored. The peers' addresses are never reached over the uplink, even while the
  tunnel is off: that traffic is blocked instead of leaving unencrypted.

## Console and SSH

The HDMI console (and the serial console on GPIO 14/15, 115200 baud) shows a status screen: version, system slot,
uplink and addresses, time sync, memory, undervoltage/throttling, storage and headscale state. Press Enter for a
menu (logs, headscale status, reboot, power off, root shell).

On the Pi, `headscale-os-edit config|conf|keys|policy` edits the files on the FAT partition and applies them.
`headscale` is the normal headscale CLI.

SSH is for root, with the keys in `authorized_keys`, and needs `SSH_ENABLE="1"`. There is no SFTP server: copy files
with `scp -O`. If `ssh` hangs although the Pi is up, its IPv6 address may not be reachable from your network (ssh
tries IPv6 first and waits long before it falls back): use `ssh -4`, or set `AddressFamily inet` for the host in
`~/.ssh/config`.

#### SSH bans

Bots try to log in within minutes of SSH being reachable. Login is key-only, so they cannot get in, but they fill
the log. [banIP](https://github.com/openwrt/packages/blob/master/net/banip/README.md) follows the log and blocks a
source on the uplink for `SSH_BAN_TIME` (default 24 hours) after one login attempt that only a bot makes:

- a user name that does not exist, or several user names in one connection;
- a failed login as root. Your own devices offer a key that works, and a device without one gets blocked too.

Blocked sources can still reach headscale (443/tcp, 3478/udp); everything else on the uplink is closed anyway. The
uplink's own subnet (for example your home connection on the same cable network) is never blocked, the WireGuard
tunnel is not affected (in server mode its port stays reachable), and a reboot lifts all bans.
`SSH_BAN_TIME="0"` switches the bans off.

```sh
/etc/init.d/banip report             # blocked sources, by set
/etc/init.d/banip search 203.0.113.7 # is an address blocked?
headscale-os-log banIP               # what banIP did
```

A complete `uci/banip` in the settings folder (see [Settings](#settings)) replaces the settings made from
`SSH_BAN_TIME`.

### Log

The Pi keeps its log for 90 days in `/data/log` on the SD card (`LOG_KEEP_DAYS`), one compressed file per day:

```sh
headscale-os-log                     # today
headscale-os-log --since 7d ssh      # the last 7 days, lines with "ssh"
headscale-os-log 203.0.113.7         # everything from one address
headscale-os-log --list              # files and sizes
logread -f                           # new messages as they arrive
```

- To spare the card, lines are written every 15 minutes and at shutdown; warnings, errors and SSH logins within about
  10 seconds. A power cut can lose up to 15 minutes of other messages.
- Successful `GET` requests that repeat, for example from an admin tool that polls the API, are logged once an hour
  per address and path, and the others are counted in one line. Failed requests and changes are always kept.
- The log never takes more than 200 MB; the oldest files are deleted first. It is not part of the backups.
- It contains visitors' IP addresses (and those of WireGuard peers), which are personal data in the EU. Set `LOG_KEEP_DAYS` to what you need.

## Backups and restore

One backup file holds everything needed to set up the same server again on a fresh card:

| In the backup | |
|---|---|
| Settings | `config.yaml`, `headscale-os.conf`, `authorized_keys`, `policy.hujson` and the files in `uci/` |
| headscale | database (users, devices, ACL policy, API keys), noise and DERP keys, ACME account and certificates, and any other file in `/data/headscale` |
| Identity | SSH host keys, WireGuard key, DHCP client ID (so the router keeps handing out the same IPv6 address) |
| `backup-info.txt` | Versions it was made with |

Not included: the [log](#log), changes to the firmware files (`config.txt`, `cmdline.txt`), and the system itself,
which is the image.

> **The backups contain secrets and are not encrypted:** private keys, and passwords and tokens from
> `headscale-os.conf`, such as the one for dynamic DNS. Protect them like passwords.

- **Automatic:** the first 10 minutes after boot, then every `BACKUP_INTERVAL` hours, if the settings or the data
  changed. They go to `headscale-os/backup/` on the SD card. **Copy them to another device:** if the card fails, they
  are gone too.
- The newest `BACKUP_KEEP` backups are kept; older ones are deleted, also after a manual backup.
- **Manual:** `headscale-os-backup` (or `headscale-os-backup --to /tmp/x.tar.gz`).

**Restore onto a fresh card:**

1. Write the image to the card, of the same release or a newer one with the same or the next headscale minor version
   (for example 0.29 → 0.30). An older headscale refuses the database, and headscale migrates it only one minor
   version at a time.
2. Copy the backup file into `headscale-os/restore/` on the card. Nothing else needs to be filled in.
3. Boot the Pi. `headscale-os/restore/result.txt` says what was restored, and the file is renamed to `*.restored`.

A settings file that you already filled in on the new card is kept instead of the one from the backup. A backup is only
restored while headscale has no database. Don't run the old and the restored card at the same time: they are the same
server.

## Upgrades

Each release has a `headscale-os-pi-<target>.hsup` bundle, signed with the project's upgrade key.

- Copy it into `headscale-os/upgrade/` on the card and boot the Pi with it, or on a running Pi (console or SSH) run
  `headscale-os-upgrade <file or https URL>` (`--check` verifies one without installing it). Over SSH, for example:

  ```sh
  scp -O headscale-os-pi-bcm2710.hsup root@headscale.example.com:/data/upgrade/
  ssh root@headscale.example.com headscale-os-upgrade --check /data/upgrade/headscale-os-pi-bcm2710.hsup
  ssh root@headscale.example.com headscale-os-upgrade /data/upgrade/headscale-os-pi-bcm2710.hsup
  ```

  `--check` verifies the bundle and prints its version without installing it.
- The bundle's signature, target and checksums are verified. headscale is stopped and its data snapshotted, the new
  system is written into the other slot and verified, and the Pi reboots into it as a **trial**.
- The trial is committed when headscale has been healthy for 60 seconds. If it is not healthy within
  `UPGRADE_TRIAL_TIMEOUT`, the snapshot is restored and the previous slot is booted again.
- `headscale-os-upgrade --status`, `--commit`, `--rollback` control it manually. The result is in
  `headscale-os/upgrade/result.txt`.
- Settings and data are kept. headscale is unavailable for a minute or two.
- headscale upgrades its database one minor version at a time, and never back: a bundle may keep the running headscale
  series or move to the next one (0.29 → 0.30, not 0.29 → 0.31 or 0.30 → 0.29). Other bundles are refused.

### Upgrading from headscale 0.29 to 0.30

headscale 0.30 has [many breaking changes](https://github.com/juanfont/headscale/releases/tag/v0.30.0-alpha.1). The
appliance handles the ones that concern it. **Read the [migration notes](MIGRATION-0.30.md) before upgrading**: they
list what to check first (ACL policy, clients, keys) and what to do if something goes wrong.

- **config.yaml:** 0.30 refuses a removed or renamed key. The keys of 0.29 (`tls_letsencrypt_*`, `acme_*`,
  `tls_cert_path`, `grpc_*`, `disable_check_updates`, `derp.auto_update_enabled`, `derp.update_frequency`,
  `automatically_add_embedded_derp_region`, the renamed `oidc.*` keys and others) are converted at every boot in the
  copy headscale reads. Once the upgrade is committed, `headscale-os/config.yaml` on the card is rewritten with the
  new keys if the result passes `headscale check config`; the old file is kept as `config.yaml.bak-0.29`. Anything else
  that headscale refuses is shown in `status.txt`; `headscale check all` lists every problem.
- **Database:** the first start migrates it (a local run of headscale, not reachable from the network), which cannot
  be undone. The snapshot taken before the upgrade is what a rollback restores.
- **Let's Encrypt:** headscale now manages its certificate with CertMagic. The first start registers a new ACME
  account and gets a new certificate in `tls.acme.cache_dir`.
- **Clients** need Tailscale 1.86 or newer.
- **Command line:** new commands and positional arguments, for example `headscale auth keys create <user>`,
  `headscale nodes set <node> --name`, `headscale policy set <file>`, `headscale check all`. Scripts that use
  `-o json` see new field names. API and auth keys made by 0.29 work until 0.32: use each one you still need once
  before then, or make it again. The gRPC API is gone, and `/api/v1` goes in 0.33.

**Manual recovery.** If a new kernel never starts (no automatic rollback is possible then on a Pi 3 / Zero 2 W),
put the card into a PC and edit `slot.txt` on the HEADSCALE drive: change `os_prefix=slot-b/` back to
`os_prefix=slot-a/` (or the other way round). On a Pi 4/5 the firmware's `tryboot` makes the first boot of a new
slot a one-time try.

## Building

Needs Docker. Builds run in a Debian container (`scripts/Dockerfile.builder`), so the host needs nothing else.

```sh
scripts/docker-build.sh bcm2710          # or bcm2711, bcm2712
# -> out/bcm2710/headscale-os-pi-bcm2710.img.xz, .hsup, .manifest, -build-info.env, SHA256SUMS
scripts/docker-build.sh --run scripts/check-image.sh bcm2710      # static checks (seconds, every target)
scripts/docker-build.sh --run scripts/ddns-test.sh bcm2710        # dynamic DNS against a simulated provider (a few minutes)
scripts/docker-build.sh --run scripts/wireguard-test.sh bcm2710   # WireGuard client and server settings (half a minute)
scripts/docker-build.sh --run scripts/log-test.sh bcm2710         # the log on the data partition (minutes)
scripts/docker-build.sh --run scripts/backup-test.sh bcm2710      # full backup and restore (minutes)
scripts/docker-build.sh --run scripts/config-test.sh bcm2710      # config conversion, database creation and migration (minutes)
scripts/docker-build.sh --run scripts/qemu-smoketest.sh bcm2710   # boot test in QEMU (about 23 minutes, 5 without the upgrade)
```

`check-image.sh` inspects the image and bundle without booting them: partition layout, FAT contents (firmware,
`config.txt` and its overlays, slot A, the board device trees, `cmdline.txt` pointing at p2, the settings folder),
the root filesystem (headscale is an arm64 binary, required tools present, no router services, package manager or
WiFi), and the bundle (manifest, checksums, signature by a key the image trusts). It also runs some of the image's own
arm64 programs with `proot` and `qemu-user`: the upgrade command has to accept the bundle, and the DHCPv6 script has to
pick the right addresses. With `REQUIRE_RELEASE_KEY=1` the
bundle must be signed by a key from `config/keys/upgrade/`; release builds in CI set it.

`ddns-test.sh` runs the image's own dynamic DNS code against a simulated provider (HTTPS and DNS): what is sent, refused
logins and certificates, private addresses, invalid settings. `wireguard-test.sh` checks the configuration made from the
WireGuard settings of both modes. `log-test.sh` and `backup-test.sh` do the same for the log and for backup and restore.
`config-test.sh` checks the config template with the image's headscale, converts configs written for headscale 0.29, and
runs the first start on a new card and on a database made by the newest headscale 0.29.x (downloaded). CI runs them for
bcm2710.

The smoketest emulates a Raspberry Pi 3 in software: a boot takes about a minute, the scenarios up to the restore
from a backup about 5 minutes. The upgrade and rollback scenarios add about 17 minutes, 10 of them waiting for the
trial timeout. `SMOKETEST_UPGRADE=0` skips them; CI skips them unless a manual run (workflow_dispatch) sets
`smoketest_upgrade`.

Environment variables: `OPENWRT_VERSION` and `HEADSCALE_VERSION` (`latest` by default; headscale is pinned to the
0.30.x series, and `latest` is its newest pre-release while it has no stable release), `HEADSCALE_SERIES`, `KEYMAP`,
`HEADSCALE_OS_VERSION`, `UPGRADE_SIGNING_KEY`.

**Upgrade signing.** Devices only install bundles signed by a key they trust: the keys in `config/keys/upgrade/`
plus the key that signed their own build. Without `UPGRADE_SIGNING_KEY`, a local key is created in
`build/upgrade-signing.sec`, so your own builds can upgrade each other. Create a key with
`scripts/gen-signing-key.sh <path>` (signify/usign format, no passphrase).

All downloads are verified: the Image Builder against OpenWrt's GPG-signed checksums (key in `config/keys/`), and
headscale against its release checksums.

## Releases

Releases are named after the commit they are built from. GitHub Actions (`.github/workflows/build.yml`) builds,
tests and publishes one when a tag `release-<commit hash>` is pushed:

```sh
tag="release-$(git rev-parse HEAD | cut -c1-7)"
git tag "$tag" && git push origin main "$tag"
```

The hash is also the version that the Pi shows (`status.txt`, `headscale-os-upgrade --status`).

- The commit history follows [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/), and
  [CHANGELOG.md](CHANGELOG.md) follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/): changes are collected
  under **Unreleased**.
- **Version numbers** are the exception, for a deliberate milestone: move the Unreleased entries to
  `## [X.Y.Z] - YYYY-MM-DD`, commit (`chore(release): X.Y.Z`) and push the tag `vX.Y.Z`.
- **Release type:** releases named after a commit are marked as pre-releases on GitHub, those with a version number
  (also `v0.y.z`) are full releases.
- The release notes are the changelog entries plus the commits since the previous release
  (`scripts/release-notes.sh`). The `UPGRADE_SIGNING_KEY` repository secret is required.
- A weekly build against the newest OpenWrt and headscale 0.30.x finds breakage upstream early. It publishes nothing.
- CI refuses to publish a release built with a headscale pre-release (alpha, beta, rc).

## Design notes

Lessons from development that are easy to break again:

- **Commands on the device:** the image's busybox lacks common tools such as `stat`, `od`, `paste` and `timeout`. Build
  and QEMU tests with the PC's tools don't notice, so `check-image.sh`, `ddns-test.sh`,
  `wireguard-test.sh`, `log-test.sh` and `backup-test.sh` run the image's own programs.
- **Everything in `/etc` is new at every boot.** What has to survive belongs in `/data`, for example the DHCP client ID
  (`/data/duid`): with a new one each time, the router hands out another address.
- **Shutdown order:** OpenWrt stops `logd` at 89 and unmounts everything at 90. A service that writes to `/data` when it
  stops needs a `STOP` below 90, and below 89 if its last log lines matter. Too late means silently lost: the clock and
  the last log lines before a reboot depend on it, and `log-test.sh` and the smoketest check both.
- **Restore:** the database is put in place last, because a data partition with a database counts as restored. After a
  power cut, the restore therefore starts again.
- **No clock:** the time jumps at the first NTP sync. Timers use the uptime.
- **USB adapters appear late,** often after the services have started: the uplink is also handled by hotplug scripts.
- **Two IPv6 addresses:** some providers route only the DHCPv6 address, not the one built from the announced prefix.
  `/etc/uci-defaults/91-headscale-os-ipv6` changes OpenWrt's DHCPv6 script for this.
- **OpenWrt's feeds change after a release.** `build.sh` works around the Image Builder misreading additional package
  tags ("openwrt:section (no such package)").
- **ddns-scripts** drops backslashes in passwords, and can't mask a `'` in its log. The first is refused, and the log
  is readable by root only.
- **Tests must not depend on timing:** CI runners and emulated programs can be slow. Wait for the result, or well
  beyond the polling interval.
- **QEMU's SD controller** (sdhost) stalls in PIO mode while its USB network adapter receives data: the smoketest
  switches the driver to DMA only (details in `qemu-smoketest.sh`).
- **VirtualBox on Windows:** Windows throttles a VM running in the background (power throttling, efficiency cores),
  and QEMU inside it runs about 5 times slower. Exclude it on the host:
  `powercfg /powerthrottling disable /path "C:\Program Files\Oracle\VirtualBox\VBoxHeadless.exe"` (and
  `VirtualBoxVM.exe` for a VM with a window).
- **Pi 4/5** have no `bootcode.bin` on the boot partition; their bootloader is in an EEPROM.

## Hardware test checklist

On a Raspberry Pi Zero 2 W with a Realtek RTL8153 USB adapter:

- [x] USB Ethernet adapter: DHCP, `status.txt` shows device and address
- [x] headscale starts after NTP; two clients register and reach each other
- [x] `free -m` with headscale idle: about 60 to 70 of 485 MB used
- [x] A/B upgrade over SSH, into slot A and slot B; settings and data kept
- [x] Same DHCP address after a reboot
- [x] Connected directly to a cable modem: public IPv4 and IPv6, dynamic DNS (deSEC), Let's Encrypt certificate
- [x] Automatic and manual backup
- [x] The log is kept across reboots, including the last lines before them; the clock goes on where it stopped
- [x] `wlan0` absent

Still open:

- [ ] Flash with Raspberry Pi Imager, edit `headscale-os.conf` and `config.yaml` in Windows Notepad
- [ ] Adapter plugged in after boot, and replugged: picked up
- [ ] Upgrade bundle dropped into `headscale-os/upgrade/`
- [ ] Forced rollback, manual `slot.txt` recovery
- [ ] Power cut during operation
- [ ] Dynamic DNS with `DDNS_IP_SOURCE_IPV4="web"` (deSEC's `checkipv4.dedyn.io`): the same address as `interface` on
  a direct connection, the router's public address behind NAT
- [ ] Dynamic DNS with `DDNS_IP_SOURCE_IPV6="web"` (`checkipv6.dedyn.io`): the Pi's own IPv6 address
- [ ] Dynamic DNS behind NAT with `DDNS_IP_SOURCE_IPV4="dnscopy"`, copying a name the router keeps up to date, with
  and without `DDNS_IP_DNS_SERVER_IPV4` (the name's authoritative server)
- [ ] WireGuard server: a peer connects from the internet, SSH through the tunnel
- [ ] Fresh card + `restore/`
- [ ] Any test on a Pi 3, 4 or 5, including `tryboot` on Pi 4/5

## License

[MIT](LICENSE). headscale, OpenWrt and the Raspberry Pi firmware are under their own licenses.
