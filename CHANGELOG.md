# Changelog

All notable changes to this project are documented here. Earlier history is in the git log.

## 1.3.0 - 2026-12-21

### Added

- `log-retention.sh`: daily 365-day retention for `SMART_HISTORY`, an optional timestamped `GUARD_LOG`, and rotated `*.log.old` watchdog logs. `--dry-run` reports what it would trim or delete and writes nothing.
- Docker json-log check: containers without `max-size` / `max-file` whose live log exceeds 10 MiB are reported. Live json-log truncation stays off by default (`DOCKER_TRUNCATE_ENABLED=0`) because truncating a live Docker json log in place can make `docker logs --tail` hang. Prefer Docker log limits. Truncation copies the log aside and truncates in place only when that variable is set to `1`.

### Changed

- README, cron example, and env example document the fifth script, the 365-day default, `--dry-run`, and Docker log limits versus in-place truncation.
- Confirmed `app-health-watchdog.sh` already uses the current health-check flow and expected-container list handling, with generic placeholders and env or local-config overrides.

## 1.2.2 - 2026-12-20

### Changed

- Example container names, TrueNAS app names, and health check URLs now use generic placeholders (`gluetun`, `app`, `jellyfin`, `caddy`, `tailscale`). Edit `APP_CONTAINER`, `VPN_CONTAINER`, and the lists at the top of `app-health-watchdog.sh` to match your host before scheduling.
- `app-health-watchdog.sh` can source an untracked local config file for host-specific lists.
- README, examples, and this changelog use the same neutral placeholders.

## 1.2.1 - 2026-12-20

### Added

- `examples/watchdogs.env.example` and `examples/cron.example` with placeholder values for the environment variables the scripts read.
- GitHub Actions workflow `.github/workflows/shellcheck.yml` that runs ShellCheck on `scripts/*.sh`.

### Changed

- README rewritten: overview table, flow diagram, per-script notes, and install steps that match the four scripts in 1.2.0.
- `.gitignore` now covers local env files, state, heartbeat, lock, and SMART history files.
- Script header comments cleaned up. Runtime behavior, environment variable names, and defaults are unchanged.

## 1.2.0 - 2026-12-19

### Added

- `app-health-watchdog.sh`: a log-only app and container health watchdog. It checks that TrueNAS apps and expected containers are running and healthy, that container restart counters are not climbing, and that local health endpoints answer (including the VPN-routed app health URL inside the VPN container, the VPN container health, and Tailscale). It never restarts, stops, or starts anything and sends no alerts. Problems are logged only when new or changed, and recovery is logged once.
- `storage-watchdog.sh`: SMART history and trend checks. Each run appends one row per drive to `SMART_HISTORY` (default `$STATE_DIR/smart-history.tsv`) and warns when a SMART error counter went up since the previous recorded run, or when the latest self-test did not complete without error. `--dry-run` does not write the history.

### Changed

- State directory hardening: `STATE_DIR` now defaults to the persistent, root-owned `/var/lib/linux-server-watchdogs` instead of `/tmp`, so lock, state, and heartbeat files survive reboots and are not exposed in a world-writable directory. The directory is created on first run and falls back to `/tmp` only if it cannot be created. `STATE_DIR` can still be overridden.
- Log defaults stay at `/var/log/<script>.log`; set `LOG_FILE` to keep logs on pool storage.
- README documents the fourth script, the SMART history, and the new state directory.

## 1.1.0 - 2026-12-15

### Added

- Heartbeat: every script writes one `OK: heartbeat` line per `HEARTBEAT_HOURS` (default 24). A stale log now means something is wrong. Heartbeat lines are never alerts.
- `storage-watchdog.sh`: ZFS scrub checks. Warns when the last completed scrub is older than `SCRUB_MAX_AGE_DAYS` (35), when a pool has no completed scrub and is older than that, and when a scrub has been running or paused for `SCRUB_STUCK_DAYS` (3) or more. `SCRUB_IGNORE_POOLS` skips pools.
- `STATE_DIR` (default `/tmp`) controls where lock, state, and heartbeat files go.
- `vpn-watchdog.sh`: `IP_CHECK_URLS` sets the public IP lookup services.
- `thermal-watchdog.sh`: logs an error and exits 1 when no temperature sensor can be read, instead of reporting a false all-clear.

### Changed

- `--dry-run` no longer writes the thermal and VPN state files, so a test run cannot advance strikes, cooldown, or the heal counter.
- `vpn-watchdog.sh` heartbeat reports when the leak check was skipped because the host IP could not be fetched.
- Replaced em dashes in script messages and comments with plain hyphens.
- README documents the new variables, the heartbeat, and scheduler scrub thresholds that can skip scrubs.

### Fixed

- `storage-watchdog.sh`: a `smartctl` exit bit 2 was always treated as "standby", which hid disks that could not be opened. It is now standby only when `smartctl` says so, and a warning otherwise.
- Redline thresholds (CPU 90, HDD 55, NVMe 75 degrees C) and the VPN heal budget (3 heals in 6 hours) are unchanged.
