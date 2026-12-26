# linux-server-watchdogs

[![ShellCheck](https://github.com/SigC1cada/linux-server-watchdogs/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/SigC1cada/linux-server-watchdogs/actions/workflows/shellcheck.yml)

Five Bash scripts for a TrueNAS SCALE or Linux Docker box that mostly runs unattended. They watch CPU and disk temperatures, ZFS and SMART health, VPN egress, and whether the apps you expect are actually up. A daily retention job trims SMART history and other timestamped logs. When something stays wrong they log it, and the thermal and VPN scripts can stop containers or power the host off.

Run them from cron as root. A healthy watchdog run is quiet except for one `OK: heartbeat` line a day. Thermal, storage, and VPN alerts go to stderr, so cron mail works, and to `WEBHOOK_URL` if you set one.

These were written for one unattended TrueNAS SCALE or Linux Docker server. Example names in the scripts and docs (`gluetun`, `app`, `jellyfin`, `caddy`, `tailscale`) are placeholders. Edit them to match your host before you schedule anything. Run each script with `--dry-run` first. The thermal script can power the machine off.

## Overview

| Script | What it watches | When it trips | What it does | Alerts |
| --- | --- | --- | --- | --- |
| [`thermal-watchdog.sh`](scripts/thermal-watchdog.sh) | CPU, HDD, NVMe temperature | Redline at CPU 90C, HDD 55C, NVMe 75C. Cool enough to restart at 75C / 48C / 65C | First redline: wait. Second: stop running containers. If it cools, start those containers again and watch for 2 hours. If it stays hot, `sync` and power off | Every 5 min. stderr and webhook on WARN, ACTION, RECOVERY, COOLDOWN, CRITICAL, ERROR |
| [`storage-watchdog.sh`](scripts/storage-watchdog.sh) | ZFS pools, scrubs, SMART on SATA/SAS/NVMe | Pool not ONLINE, 80% full, I/O errors, SMART errors, NVMe wear 85%, scrub older than 35 days or stuck 3 days, SMART counters that went up since the last run | Logs a warning. Does not touch disks or pools | Daily. One WARNING line if anything failed |
| [`vpn-watchdog.sh`](scripts/vpn-watchdog.sh) | VPN container health and the app container's public IP | App IP equals host WAN IP, VPN down or unhealthy, stale container network, missing egress IP, app IP != VPN IP | Leak: stop the app now. Other faults: wait one cycle, then restart the stack. After 3 restarts in 6 hours, stop the app | Every 5 min. stderr and webhook on WARN, ACTION, CRITICAL, ERROR, recovery |
| [`app-health-watchdog.sh`](scripts/app-health-watchdog.sh) | TrueNAS apps, expected containers, restart counts, local HTTP checks | App not RUNNING, container missing/stopped/unhealthy/OOM-killed, restart count rose, health URL failed, Gluetun unhealthy, Tailscale not Running | Writes the log. Does not restart or stop anything | Every 5 min. Log file only |
| [`log-retention.sh`](scripts/log-retention.sh) | SMART history TSV, optional timestamped guard log, rotated `*.log.old` files, Docker json logs | Rows or files older than 365 days. Docker json logs over 10 MiB with no Docker-level rotation | Trims history and guard logs, deletes expired `*.log.old` files. Reports oversized Docker json logs. Live json-log truncation stays off unless `DOCKER_TRUNCATE_ENABLED=1` | Daily. One summary line |

Schedules match [`examples/cron.example`](examples/cron.example).

## How it fits together

```mermaid
flowchart TD
  cron[cron] --> thermal[thermal-watchdog.sh]
  cron --> storage[storage-watchdog.sh]
  cron --> vpn[vpn-watchdog.sh]
  cron --> app[app-health-watchdog.sh]
  cron --> retention[log-retention.sh]

  thermal --> state["/var/lib/linux-server-watchdogs"]
  storage --> state
  vpn --> state
  app --> state
  retention --> state

  thermal --> alerts[stderr / webhook]
  storage --> alerts
  vpn --> alerts
  app --> logonly[log file]
  retention --> logonly

  thermal --> thermalAct[stop containers or power off]
  vpn --> vpnAct[restart stack or stop app]
  storage --> storageAct[warn only]
```

State, locks, heartbeats, and the SMART history TSV live in `STATE_DIR` (default `/var/lib/linux-server-watchdogs`). If `WEBHOOK_URL` is set, thermal, storage, and VPN POST a one-line message. Discord and Slack URLs get JSON. Anything else gets plain text.

## Watchdog details

### thermal-watchdog.sh

State is in `$STATE_DIR/thermal-watchdog.state`. Every 5 minutes:

1. First redline: log a warning and wait. A transcode or scrub can spike and drop.
2. Second redline in a row: save the names of running containers, `docker stop -t 30` them, enter cooldown. Containers that were already stopped are left alone.
3. Cooldown: if temps are back at the safe values, start only the containers this script stopped, then watch for 2 hours. If it is still at redline, or still above the safe values after two cooldown checks, `sync` and power off.
4. Those 2 hours: another redline powers off immediately. If the window ends with no new redline, it goes back to normal watch.

CPU comes from `sensors` (`Package id 0`, or `Tctl` / `Tdie`) or the hottest `/sys/class/thermal` zone under 150C. HDD temps use `smartctl -n standby`, so a sleeping disk stays asleep. NVMe partitions are skipped. If nothing readable comes back, it logs `ERROR: no temperature sensor could be read` and exits 1. Better a loud failure than a fake all-clear.

`--dry-run` prints what it would log. It does not stop containers, power off, or write state.

### storage-watchdog.sh

Daily is enough. On a problem it appends one warning line, copies it to stderr, and exits 1. It warns if:

- a ZFS pool is not `ONLINE`, is 80% full or more, or has read, write, or checksum errors
- a SATA or SAS disk fails SMART, or has reallocated, pending, or uncorrectable sectors
- an NVMe drive fails SMART, has a critical warning, has media errors, or is at 85% used or more
- the last completed scrub is 35 or more days old, or the pool has no completed scrub and is itself that old (a canceled scrub does not count)
- a scrub has been running or paused for 3 or more days
- `smartctl` could not open a disk (a disk in standby is not a warning)
- a SMART error counter went up since the last recorded run
- the latest SMART self-test failed (running, aborted, or interrupted does not warn)

Each run appends one row per drive to `SMART_HISTORY` (default `$STATE_DIR/smart-history.tsv`):

`date_time`, `dev`, `realloc`, `pending`, `offline_uncorr`, `reported_uncorr`, `crc`, `temp_c`, `nvme_pct_used`, `nvme_media_errors`, `selftest`

Missing values are `na`. The trend check compares each drive to its last row, so a counter that is high but unchanged does not warn again from this check. The absolute SMART checks still fire. `--dry-run` reads the history and does not write it. `log-retention.sh` drops rows older than 365 days and always keeps the most recent row per drive.

Some scrub schedulers skip a run when the last scrub is newer than a day threshold. This script checks scrub age itself. If it reports overdue, start one with `zpool scrub <pool>`.

`--dry-run` and `--verbose` print the summary. A quiet daily run writes nothing except the heartbeat when it is due.

### vpn-watchdog.sh

Defaults are containers `gluetun` and `app`. Those names are placeholders. Set `VPN_CONTAINER` and `APP_CONTAINER` to the containers on your host. If the app container is left in `created` or `exited`, for example when a heal recreates it while the VPN container is unhealthy during a WAN outage and Compose then refuses to start it, the script starts it with `docker start` once the VPN container is running and healthy (or has no healthcheck). While the VPN container is down or unhealthy it waits and does not try to start the app. These starts count toward the same limit of 3 heals in 6 hours. If this watchdog stopped the app itself, after a leak or after reaching the heal limit, it records that in its state file and leaves the app stopped until someone starts it again. `--dry-run` only reports that it would start the app.

1. If the app's IPv4 address matches the host WAN address, stop the app with `docker stop -t 15`. No second sample.
2. Other problems (VPN down or unhealthy, app stuck on an old container network, no egress IP, app IP different from VPN IP): first hit waits one cycle. Second hit restarts. With Compose labels it runs `docker compose restart` on the VPN service, then `up -d --force-recreate` on the app. Without Compose it restarts both containers, 10 seconds apart.
3. At most 3 restarts in 6 hours. The next failure stops the app.

The leak check needs the host's public IP. If that lookup fails, the leak check is skipped and the heartbeat says `leak check SKIPPED`. The app IP is still compared to the VPN IP. `--dry-run` does not stop, restart, or change the strike and heal counters.

### app-health-watchdog.sh

This one only writes the log. It checks:

1. TrueNAS apps from `midclt call app.query` are `RUNNING`, except names in `IGNORED_APPS`. Skipped if `midclt` is missing.
2. Every name in `EXPECTED_CONTAINERS` exists, is running, is not `unhealthy`, and was not OOM-killed. A stopped VPN-routed app (`VPN_APP_CONTAINER`, default `app`) is logged with a pointer at `vpn-watchdog.log`. Any other container on the host is flagged unless it is in `IGNORED_CONTAINERS` or matches an ignored app name.
3. A Docker restart count that went up since the last run.
4. Each `HEALTH_URLS` entry returns an accepted HTTP code. The VPN-routed app health URL is checked from inside the VPN container. VPN container health and Tailscale backend state are checked too.

A problem is logged when the set of problems changes, and recovery is logged once. `--verbose` and `--dry-run` always print the result. `--dry-run` writes nothing. The script exits 0 even when checks fail.

The app, container, and URL lists sit at the top of the script. The defaults are placeholders (`gluetun`, `app`, `jellyfin` on port 8096, `caddy` on port 80, `tailscale`). You must edit those lists, or put the real names in an untracked local config file, before you schedule the script. `HEARTBEAT_HOURS` is hard-coded to 24 here.

Each expected container is checked for presence, running state, health, OOM kill, and a restart count that went up since the last run. Any other container on the host is flagged unless it is in `IGNORED_CONTAINERS` or matches an ignored app name. Update `EXPECTED_CONTAINERS` when you add a container on purpose.

### log-retention.sh

Daily is enough. Default retention is 365 days (`RETENTION_DAYS`). The script:

1. Trims `SMART_HISTORY` (default `$STATE_DIR/smart-history.tsv`). It keeps the header, keeps lines whose timestamp cannot be parsed, drops rows older than the retention window, and always keeps the most recent row per drive so the storage trend check still has a baseline.
2. Trims `GUARD_LOG` when that variable is set. Lines are expected to start with `YYYY-MM-DD HH:MM:SS`. Lines without that timestamp stay. Leave `GUARD_LOG` unset to skip this step. Point it at a Tdarr guard log, or any similar timestamped log, if you keep one.
3. Deletes `*.log.old` files older than the retention window in `OLD_LOG_DIRS` (default `/var/log`).
4. Inspects Docker json logs under `DOCKER_ROOT`. Containers that already have `max-size` or `max-file` are skipped. A live json log larger than 10 MiB with no Docker-level rotation is reported.

`--dry-run` prints what it would trim or delete and writes nothing.

Docker log limits (`max-size` / `max-file` on the daemon or the container) are the right way to cap container logs. Live json-log truncation is disabled by default (`DOCKER_TRUNCATE_ENABLED=0`) because truncating a live Docker json log in place can make `docker logs --tail` hang for that container. The script still reports oversized logs so you can add Docker rotation. Set `DOCKER_TRUNCATE_ENABLED=1` only if you accept in-place truncation. When truncation is on, the script copies the live log aside as gzip and then truncates it in place. It never renames a live Docker log. At most two saved copies are kept per container, and saved copies older than the retention window are deleted.

On a standard Docker host, `DOCKER_ROOT` defaults to `/var/lib/docker/containers`. On TrueNAS SCALE, app container logs often live under `/mnt/.ix-apps/docker/containers`. The script uses that path when the standard Docker directory is missing. Override `DOCKER_ROOT` if yours differs.

## Quick start

Before you install or schedule anything, edit the placeholder container names, health check URLs, and environment variables to match your host. That includes `APP_CONTAINER`, `VPN_CONTAINER`, and the lists at the top of `app-health-watchdog.sh`. The values in this repo are examples only.

### What you need

Run all five as root. SMART, Docker, log retention, and power-off need it.

- Bash 4 or newer
- `smartctl` (smartmontools) for thermal and storage
- `zpool` for pool checks. Already on TrueNAS. Storage skips ZFS if `zpool` is missing
- `sensors` (lm-sensors), optional. Without it, thermal reads `/sys/class/thermal`
- Docker for the VPN script and for app-health container checks. Thermal uses Docker if it is there
- `curl` and `python3` for app-health. TrueNAS app checks use `midclt`
- `curl` or `wget` on the host and inside the VPN and app containers
- `awk`, `find`, and GNU `date` / `stat` for log retention. `gzip` is needed only if you enable Docker json-log truncation

TrueNAS SCALE has `smartctl` and `zpool`. It does not have `lm-sensors`, and `apt` is disabled, so keep the thermal-zone fallback. On Debian, Ubuntu, or Proxmox:

```bash
sudo apt update && sudo apt install -y smartmontools lm-sensors
```

### Install

```bash
git clone https://github.com/SigC1cada/linux-server-watchdogs.git
cd linux-server-watchdogs
```

On TrueNAS, put the scripts on the pool so an upgrade does not wipe them. Replace `<pool>` with your pool name:

```bash
sudo mkdir -p /mnt/<pool>/scripts
sudo cp scripts/*.sh /mnt/<pool>/scripts/
sudo chmod 755 /mnt/<pool>/scripts/*.sh
```

On other Linux hosts:

```bash
sudo install -m 755 scripts/thermal-watchdog.sh /usr/local/sbin/thermal-watchdog.sh
sudo install -m 755 scripts/vpn-watchdog.sh /usr/local/sbin/vpn-watchdog.sh
sudo install -m 755 scripts/storage-watchdog.sh /usr/local/sbin/storage-watchdog.sh
sudo install -m 755 scripts/app-health-watchdog.sh /usr/local/sbin/app-health-watchdog.sh
sudo install -m 755 scripts/log-retention.sh /usr/local/sbin/log-retention.sh
```

Logs default to `/var/log`. On TrueNAS, `/var/log` does not survive reboot. Point `LOG_FILE` at the pool if you want to keep them.

### Config

You must edit the placeholders before cron runs these scripts. Copy [`examples/watchdogs.env.example`](examples/watchdogs.env.example) and fill in the container names, health URLs, and any other values for your host. Thermal, storage, and VPN read environment variables. They do not source a `.env` file. App-health also reads those variables, and it will source an untracked local file if one is present (`app-health-watchdog.local.conf` next to the script, `/etc/linux-server-watchdogs/app-health-watchdog.local.conf`, or `APP_HEALTH_CONFIG`). Keep host-specific lists in that local file or in env overrides.

TrueNAS: put overrides in the cron Command field.

```bash
CPU_MAX=85 HDD_MAX=50 /mnt/<pool>/scripts/thermal-watchdog.sh
VPN_CONTAINER=gluetun APP_CONTAINER=app /mnt/<pool>/scripts/vpn-watchdog.sh
WEBHOOK_URL='https://discord.com/api/webhooks/YOUR_ID/YOUR_TOKEN' /mnt/<pool>/scripts/storage-watchdog.sh
```

On a normal crontab, set the variables above the jobs, or source the env file in each line (see the cron example).

`STATE_DIR` and `LOG_FILE` apply to all five scripts. The rest of this table is for thermal, storage, and VPN:

| Variable | Default | Meaning |
| --- | --- | --- |
| `STATE_DIR` | `/var/lib/linux-server-watchdogs` | Locks, state, heartbeats, SMART history. Created if missing. Falls back to `/tmp` only if that fails |
| `LOG_FILE` | `/var/log/<script>.log` | Per-script log. Copied to `LOG_FILE.old` past 512 KB |
| `HEARTBEAT_HOURS` | `24` | Hours between heartbeat lines. `0` turns it off. App-health stays at 24 |
| `ALERT_STDERR` | `true` | Copy alert lines to stderr. `false` keeps them in the log only |
| `WEBHOOK_URL` | unset | Optional webhook. 10 second timeout. A failed POST does not block a stop or power-off |

Thermal: `CPU_MAX` / `CPU_SAFE` (90 / 75), `HDD_MAX` / `HDD_SAFE` (55 / 48), `NVME_MAX` / `NVME_SAFE` (75 / 65), `PROBATION_SECS` (7200).

VPN: `VPN_CONTAINER` (`gluetun`), `APP_CONTAINER` (`app`), `MAX_HEALS_PER_WINDOW` (3), `HEAL_WINDOW_SECS` (21600), `IP_CHECK_URLS` (`https://api.ipify.org https://ifconfig.me/ip`). Change the container names to match your host.

Storage: `POOL_CAP_WARN` (80), `NVME_WEAR_WARN` (85), `SCRUB_MAX_AGE_DAYS` (35, `0` turns scrub checks off), `SCRUB_STUCK_DAYS` (3), `SCRUB_IGNORE_POOLS` (empty), `SMART_HISTORY` (`$STATE_DIR/smart-history.tsv`).

App-health: `LOG_FILE`, `STATE_DIR`, `VPN_CONTAINER`, `VPN_APP_CONTAINER` (`app`), `VPN_APP_HEALTH_URL` (`http://127.0.0.1:8080/`), `TAILSCALE_CONTAINER`, `EXPECTED_CONTAINERS`, `IGNORED_APPS`, `IGNORED_CONTAINERS`, and `HEALTH_URLS`. Edit the lists in the script, in the environment, or in the untracked local config file.

Log retention: `RETENTION_DAYS` (365), `SMART_HISTORY` (`$STATE_DIR/smart-history.tsv`), `GUARD_LOG` (unset), `OLD_LOG_DIRS` (`/var/log`), `DOCKER_ROOT` (auto: `/var/lib/docker/containers`, or `/mnt/.ix-apps/docker/containers` on TrueNAS SCALE), `DOCKER_ARCHIVE` (`$STATE_DIR/docker-log-archive`), `DOCKER_MAX_BYTES` (10 MiB), `DOCKER_KEEP_COPIES` (2), `DOCKER_TRUNCATE_ENABLED` (`0`).

### Dry-run, then cron

Edit the placeholders first. Then dry-run each script and only schedule it after the dry-run output matches your host.

```bash
sudo /usr/local/sbin/thermal-watchdog.sh --dry-run
sudo /usr/local/sbin/vpn-watchdog.sh --dry-run
sudo /usr/local/sbin/storage-watchdog.sh --dry-run
sudo /usr/local/sbin/app-health-watchdog.sh --dry-run
sudo /usr/local/sbin/log-retention.sh --dry-run
```

A healthy thermal dry-run looks like:

```text
DRY-RUN OK (stage=normal): CPU=39C sda=35C sdb=39C nvme0n1=42C
```

VPN dry-run prints the VPN IP, app IP, and host WAN IP, and `no leak`. App-health prints `OK: all N checks pass` when everything is up. Log retention prints one `DRY-RUN retention 365d:` summary line.

```cron
*/5 * * * * /usr/local/sbin/thermal-watchdog.sh
*/5 * * * * /usr/local/sbin/vpn-watchdog.sh
15 4 * * * /usr/local/sbin/storage-watchdog.sh
*/5 * * * * /usr/local/sbin/app-health-watchdog.sh
30 4 * * * /usr/local/sbin/log-retention.sh
```

Full example: [`examples/cron.example`](examples/cron.example).

On TrueNAS SCALE add one cron job per script under System > Advanced Settings > Cron Jobs. Run as root. Hide Standard Output. Leave Hide Standard Error unchecked so alerts can mail. See [Managing Cron Jobs](https://www.truenas.com/docs/scale/25.10/scaletutorials/systemsettings/advanced/managecronjobsscale/).

If Jellyfin (or anything else) runs as a systemd unit instead of a container, thermal will not stop it. Add `systemctl stop` / `systemctl start` next to the Docker calls if you want that service to follow the same cooldown.

## Alerts, heartbeat, logs

A healthy watchdog run writes nothing and prints nothing, except the daily heartbeat. Cron mail then only fires when thermal, storage, or VPN has something to say. `log-retention.sh` writes one summary line each day.

On those three scripts, `ALERT_STDERR` defaults to `true`. Alert lines go to stderr with the same timestamp as the log. Lines that start with `OK` or `DRY-RUN` are not alerts. `--dry-run` prints on stdout only.

If `WEBHOOK_URL` is set, an alert (not a dry run) sends one POST:

| URL | Body |
| --- | --- |
| `discord.com/api/webhooks/` or `discordapp.com/api/webhooks/` | JSON `{"content":"..."}` |
| `hooks.slack.com/` | JSON `{"text":"..."}` |
| Anything else, including ntfy.sh | Plain text |

The message starts with the hostname and script name. App-health and log-retention do not use stderr alerts or webhooks.

Each watchdog writes `OK: heartbeat (...)` every `HEARTBEAT_HOURS` (24 by default, 10 minute grace for cron jitter). Heartbeats are not alerts. If the log has no recent heartbeat, cron stopped, the script died before logging, or the box was down:

```bash
find /var/log -name '*-watchdog.log' -mmin +1500
```

| Log | Script |
| --- | --- |
| `/var/log/thermal-watchdog.log` | thermal-watchdog.sh |
| `/var/log/vpn-watchdog.log` | vpn-watchdog.sh |
| `/var/log/storage-watchdog.log` | storage-watchdog.sh |
| `/var/log/app-health-watchdog.log` | app-health-watchdog.sh |
| `/var/log/log-retention.log` | log-retention.sh |

Keep `STATE_DIR` root-owned. Each script takes a non-blocking lock there so a slow run does not overlap the next tick. `--dry-run` does not write a heartbeat. Log retention `--dry-run` also leaves `LOG_FILE` unchanged.

## Notes

- Scripts use `set -u`. State files are parsed as `KEY=value` lines, not sourced, because these run as root. App-health may source an untracked local config file that you create and keep root-owned.
- ShellCheck runs on `scripts/*.sh` in CI.
- Healthy runs stay quiet. The heartbeat is how you tell the job is still running. App-health logs a problem set only when it changes.
- Thermal waits for two redline samples before stopping containers, uses lower "safe" temps before restart, and powers off if the box stays hot.
- A confirmed VPN leak stops the app on the first match. Other VPN faults get a few restarts, then the app is stopped.
- Storage only warns. The SMART history is there so a counter that is climbing shows up even if the disk still says PASSED. Daily retention keeps 365 days of that history and the latest row per drive.
- Cap Docker container logs with `max-size` and `max-file`. Leave `DOCKER_TRUNCATE_ENABLED=0` unless you accept in-place json-log truncation.
- No extra daemon. Cron plus Bash, `smartctl`, and whatever of `zpool`, `sensors`, Docker, and `curl` the checks need.

## License

[MIT](LICENSE) (c) 2026 SigC1cada
