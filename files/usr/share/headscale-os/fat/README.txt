headscale-os-pi - settings folder
=================================

This folder is on the SD card's first partition ("HEADSCALE"). Edit the files
here with any text editor (Notepad works), on Windows, macOS or Linux, then put
the card back into the Raspberry Pi and power it on. The Pi reads this folder
at every boot.

  config.yaml        headscale configuration. REQUIRED: replace every
                     CHANGE-ME (server_url, tls.acme.hostname,
                     tls.acme.email, dns.base_domain). headscale does not
                     start while a CHANGE-ME is left, or while the file has
                     a key headscale does not know. Keys of headscale 0.29
                     are converted (the old file is kept as
                     config.yaml.bak-0.29).
  headscale-os.conf  appliance settings: network (static IP), SSH, dynamic
                     DNS, remote syslog, WireGuard tunnel, backups, time. All
                     commented out = defaults (DHCP on the wired uplink, SSH
                     off).
  authorized_keys    SSH public keys for root (one per line). Used when
                     SSH_ENABLE="1" in headscale-os.conf.
  policy.hujson      optional: initial ACL policy. Imported into headscale's
                     database on the first start, then renamed to
                     policy.hujson.imported.
  uci/               optional: complete OpenWrt UCI files (network,
                     firewall, system, ...) that replace the defaults.
  upgrade/           drop a headscale-os-pi-<target>.hsup file here and
                     reboot to upgrade. The result is written to
                     upgrade/result.txt.
  backup/            automatic full backups: the settings in this folder,
                     headscale's database and all keys (written by the Pi).
                     They contain SECRETS: keep copies somewhere safe, not
                     only on this card.
  restore/           put a backup file here before the first boot of a
                     freshly written card to restore a previous installation.
                     Nothing else needs to be filled in. The result is written
                     to restore/result.txt.
  status.txt         written by the Pi: version, IP address, headscale
                     state and recent problems. Read it after a boot.

Network: the Pi needs a wired connection. On a Raspberry Pi Zero 2 W use a
USB Ethernet adapter on the USB port marked "USB" (not "PWR"), with an OTG
adapter or cable. WiFi is not used.

Windows may offer to format other partitions of this card: always answer
"Cancel". They hold the system and headscale's data.

Full documentation: https://github.com/nanosonde/headscale-os-pi
