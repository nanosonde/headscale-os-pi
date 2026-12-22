# Migrating from headscale 0.29 to 0.30

These notes are for anyone running headscale-os-pi with headscale 0.29.x who wants to move to an image with
headscale 0.30.x.

> [!WARNING]
> headscale 0.30 is still a **pre-release** (beta), and so are the images of the `headscale-0.30` branch. Don't
> upgrade a server you depend on yet. These notes describe the branch as it is; they will be updated until 0.30 is
> stable.

headscale 0.30 has many breaking changes ([release notes](https://github.com/juanfont/headscale/releases/tag/v0.30.0-beta.1)):
the configuration is checked strictly, the command line is new, gRPC is gone, and the database migration cannot be
undone. The appliance handles the parts that concern it by itself. This document lists what it does, what you have to
check before, and what to do if something goes wrong.

## In short

| | Done by the appliance | Your part |
|---|---|---|
| `config.yaml` | 0.29 keys are converted, at every boot and on the card after the upgrade | Check settings the converter doesn't know (see [Config](#config)) |
| Database | Migrated at the first start of 0.30, snapshot kept for a rollback | Make a backup and copy it off the card |
| ACL policy | Kept | Check it against the stricter rules of 0.30 |
| Let's Encrypt | New account and certificate at the first start | Don't retry failed upgrades many times in a row |
| Clients | | Tailscale **1.86** or newer on every device |
| Your scripts and tools | | Update them for the new CLI and API |

## Before you upgrade

1. **Run the newest release from `main`** (headscale 0.29.x). headscale 0.30 migrates only a 0.29 database.
2. **Make a backup and copy it off the card:** `headscale-os-backup`, then copy the newest file from
   `headscale-os/backup/`. The upgrade also takes a snapshot of the database for its automatic rollback, but it is on
   the same card.
3. **Update every Tailscale client to 1.86 or newer.** headscale 0.30 refuses older clients.
4. **Check the ACL policy.** headscale 0.30 refuses some policies that 0.29 accepted. **A stored policy that 0.30
   refuses stops headscale at startup**, and the upgrade then rolls back. On the Pi, save the policy:

   ```sh
   headscale policy get > /tmp/policy.hujson          # database mode (the default)
   ```

   (in file mode it is `headscale-os/policy.hujson` on the card). Copy the file to a PC, download the headscale 0.30
   binary for the PC from the [release page](https://github.com/juanfont/headscale/releases) and run
   `headscale check policy policy.hujson`. It needs no server and changes nothing. It cannot check user names against
   your users; the upgrade does that. The changes most likely to matter:
   - SSH rules: `dst` no longer accepts `autogroup:member` (use `autogroup:self`, tags or the user), and `check` no
     longer accepts tags or `autogroup:tagged` as `src`.
   - Grants: each `ip` entry takes one port or range: `"tcp:80", "tcp:443"`, not `"tcp:80,443"`.
   - `tagOwners` must list each permitted user, group or tag directly; `user:*@domain` is refused there and in
     `groups`.
   - Routes in `autoApprovers` must not have host bits: `10.0.0.0/24`, not `10.0.0.1/24`.
   - A policy without `acls` or `grants` now allows only tailnet addresses and approved routes.

   Fix the policy while still on 0.29: `headscale policy set -f /tmp/policy.hujson`.
5. **Check the config for what the converter does not touch** (see [Config](#config)): values headscale 0.30 reads
   more strictly, such as `yes`/`no` for booleans or durations without a unit.
6. **API keys and auth keys** made by 0.29 keep working on 0.30 and 0.31. Use each one you still need at least once
   before headscale 0.32, or make it again. API keys of the old form `prefix.secret` must be made again before 0.32.
7. **Scripts and tools** that use the `headscale` CLI, `-o json` or gRPC: see [Command line](#command-line). The
   REST API `/api/v1` keeps working until 0.33.

## The upgrade

The upgrade is the usual one: put `headscale-os-pi-<target>.hsup` into `headscale-os/upgrade/` and reboot, or run
`headscale-os-upgrade <file or URL>`. Then the Pi:

1. verifies the bundle, stops headscale, snapshots `/data/headscale` and boots the new system as a **trial**;
2. converts `config.yaml` in the copy headscale reads (`/data/headscale/config.yaml`). The file on the card stays as it
   is during the trial, so a rollback to 0.29 finds it unchanged;
3. checks the config with `headscale check all`;
4. **migrates the database** with a short local run of headscale (only reachable from the Pi itself, no Let's
   Encrypt). The status shows `migrating the database (can take minutes)`;
5. starts headscale. Its first start registers a new Let's Encrypt account and gets a new certificate (0.30 manages
   certificates with CertMagic; the files of 0.29 stay unused in `tls.acme.cache_dir`);
6. commits the trial when headscale has been healthy for 60 seconds, and then rewrites `headscale-os/config.yaml` on
   the card with the new keys, if the result passes `headscale check config`. The old file is kept as
   `headscale-os/config.yaml.bak-0.29`.

The result is in `headscale-os/upgrade/result.txt` and `status.txt`. headscale is unavailable for a few minutes.

If headscale is not healthy within `UPGRADE_TRIAL_TIMEOUT` (default 600 seconds), the database snapshot is restored
and the Pi boots 0.29 again.

## After the upgrade

- `status.txt` shows headscale 0.30 on its version line, and `headscale started`.
- `headscale nodes list` shows your nodes; the clients reconnect by themselves.
- `headscale-os/config.yaml` on the card has the new keys. Compare it with `config.yaml.bak-0.29` if you like, then
  delete the backup.
- `headscale check all` lists every problem the config has (also warnings).

## Config

headscale 0.30 stops on an unknown key, a removed key or a value of the wrong type, and names the key. The appliance
converts these keys of 0.29:

| headscale 0.29 | headscale 0.30 |
|---|---|
| `tls_letsencrypt_hostname` | `tls.acme.hostname` |
| `acme_email`, `acme_url` | `tls.acme.email`, `tls.acme.url` |
| `tls_letsencrypt_cache_dir`, `tls_letsencrypt_challenge_type`, `tls_letsencrypt_listen` | `tls.acme.cache_dir`, `tls.acme.challenge_type`, `tls.acme.http_listen_addr` |
| `tls_cert_path`, `tls_key_path` | `tls.cert_path`, `tls.key_path` (dropped when empty) |
| `disable_check_updates: true` | `check_updates: false` |
| `derp.auto_update_enabled`, `derp.update_frequency` | `derp.refresh_interval` (`0` when updates were off) |
| `derp.server.automatically_add_embedded_derp_region` | `derp.server.add_region_to_map` |
| `oidc.allowed_users` | `oidc.allowed_emails` |
| `oidc.email_verified_required` | `oidc.require_verified_email` |
| `oidc.only_start_if_oidc_is_available` | `oidc.require_provider_at_startup` |
| `oidc.client_secret_path: /x` | `oidc.client_secret: "file:/x"` |
| `grpc_listen_addr`, `grpc_allow_insecure`, `derp.server.stun`, `tuning.notifier_send_timeout`, `database.gorm.prepare_stmt`, `metrics_enabled`, `changes_check_interval`, `node_update_check_interval`, `tls_client_auth_mode`, `oidc.namespace`, `oidc.user` | removed |

Comments and the order of the other keys are kept. The converter is not used when the file has both a `tls:` block
and the old `tls_*`/`acme_*` keys; merge them by hand.

Not converted, fix by hand if you have them:

- Booleans must be `true` or `false`: `yes`, `no`, `on`, `off` stop headscale.
- Durations need a unit: `30s`, not `30`.
- `unix_socket_permission` must be a quoted string, such as `"0770"`.
- `prefixes.v4` must be inside `100.64.0.0/10` (and outside `100.115.92.0/23`), `prefixes.v6` inside
  `fd7a:115c:a1e0::/48`. Nodes with addresses outside these ranges also stop headscale.
- `derp.server.ipv4` and `ipv6` must be addresses, not host names.
- `derp.paths` and `dns.extra_records_path` files must end in `.yaml`, `.yml`, `.json` or `.hujson`.
- An invalid entry in `dns.extra_records` (or in the `extra_records_path` file) stops headscale (since
  0.30.0-beta.1).
- Keys are lower case, and a key may not be set both dotted and nested.

To preview the conversion on a PC (Linux or macOS), with a copy of the card's file:

```sh
sh files/usr/libexec/headscale-os/config-migrate config.yaml config-0.30.yaml
headscale check config config-0.30.yaml        # the headscale 0.30 binary for the PC
```

## Command line

The `headscale` command line is new; the old command names are gone. The ones used most on the appliance:

| headscale 0.29 | headscale 0.30 |
|---|---|
| `headscale preauthkeys create --user 1 --expiration 1h` | `headscale auth keys create alice --expiry 1h` |
| `headscale preauthkeys list` | `headscale auth keys list` (`--all` for used and expired ones) |
| `headscale apikeys create --expiration 90d` | `headscale api keys create -e 90d` |
| `headscale apikeys expire --prefix P` | `headscale api keys delete P` |
| `headscale nodes rename --identifier 1 name` | `headscale nodes set 1 --name name` |
| `headscale nodes delete --identifier 1` | `headscale nodes delete 1` (ID, name or tailnet IP) |
| `headscale nodes list-routes`, `approve-routes -i 1 -r R` | `headscale nodes routes list`, `headscale nodes routes set 1 R` |
| `headscale users destroy --name alice` | `headscale users delete alice` |
| `headscale policy set -f FILE` | `headscale policy set FILE` |
| `headscale configtest` | `headscale check all` |
| `headscale health` | `headscale debug health` |

- `-o json` prints camelCase keys and string IDs; `yaml` is gone.
- Commands that delete keys or reject requests ask first; in scripts add `--force`.
- The CLI refuses to talk to a server of another minor version.
- `headscale --help` and `man headscale` list everything.

## If something goes wrong

| What you see | Cause | What to do |
|---|---|---|
| The upgrade rolled back; `result.txt` says *not healthy* | headscale did not start on 0.30 | Look at `status.txt` and the log (`headscale-os-log`, or `logread` during the trial) for the reason, fix it on 0.29 (usually the policy or the config), upgrade again |
| `headscale NOT started: headscale-os/config.yaml: …` | A key or value 0.30 refuses | Fix the named key in `headscale-os/config.yaml`; `headscale check all` lists every problem |
| `preparing the database failed: … parsing policy: …` | The stored policy is invalid under 0.30 (the database is migrated already) | Write a corrected policy to a file and store it while headscale is stopped: `headscale policy set FILE --bypass-server-and-access-database-directly --force`, then `/etc/init.d/headscale start`. During a trial, do it before the timeout, or let it roll back and fix the policy on 0.29 |
| `preparing the database failed: the database was not ready after 15 minutes` | Very slow card or a very large database | Check the card; the log of the attempt is `/var/run/headscale-os/headscale-db-prepare.log` |
| headscale runs, but HTTPS fails | No certificate yet | Let's Encrypt allows only a few certificates for the same name per week: avoid repeated upgrade attempts in a row; see the log for `acme` errors |
| Devices can't log in | Tailscale older than 1.86 | Update the client |
| `bundle has headscale …` when upgrading | The bundle would skip a minor version or go back | Upgrade one minor version at a time; there is no way back to 0.29 except a backup |

**Back to 0.29 after the upgrade was committed:** the database can't be used by 0.29 any more.
`headscale-os-upgrade --rollback` boots the previous slot and restores the snapshot taken before the upgrade; all
changes since then (new nodes, users, keys) are lost. Restore `config.yaml.bak-0.29` as `config.yaml` too. Images of
0.30 refuse bundles with an older headscale.

## Not verified yet

- The upgrade of a real Pi from 0.29 to 0.30 (the steps are tested one by one in CI and QEMU, the A/B upgrade in QEMU
  is not possible).
- The Pi 4 and Pi 5 images with 0.30.
- Getting the Let's Encrypt certificate with 0.30 on a public server.
