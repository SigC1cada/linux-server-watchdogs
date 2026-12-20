#!/usr/bin/env bash
# app-health-watchdog.sh - log-only app and container health checks
# Records TrueNAS app state, expected containers, restart-count increases,
# OOM kills, and local health endpoints. Writes findings to the log.
# Usage: app-health-watchdog.sh [--verbose|--dry-run]
# Log:   /var/log/app-health-watchdog.log (override with LOG_FILE)
# State: /var/lib/linux-server-watchdogs/ (override with STATE_DIR)
# Requires: bash, docker, curl, python3; optional: midclt (TrueNAS)
#
# The names, URLs, and ports below are placeholders for a generic Linux Docker host.
# Edit the lists at the top of this script to match your host before you
# schedule it. Keep host-specific lists in an untracked local file or in
# environment overrides. Do not commit those values.

set -u

LOG_FILE="${LOG_FILE:-/var/log/app-health-watchdog.log}"
STATE_DIR="${STATE_DIR:-/var/lib/linux-server-watchdogs}"
mkdir -p "$STATE_DIR" 2>/dev/null || STATE_DIR=/tmp   # fall back to /tmp only if the state directory cannot be created
RESTART_STATE="$STATE_DIR/app-health-restarts.state"
SIG_FILE="$STATE_DIR/app-health-signature.state"
HEARTBEAT_FILE="$STATE_DIR/app-health-watchdog.heartbeat"
LOCK_FILE="$STATE_DIR/app-health-watchdog.lock"
HEARTBEAT_HOURS=24
MODE="${1:-}"

# --- Host lists (placeholders). Edit these for your containers and apps. ---
# TrueNAS apps that are intentionally stopped and must be ignored.
IGNORED_APPS="${IGNORED_APPS:-homepage}"
# One-shot helper containers that normally sit in Exited (0).
IGNORED_CONTAINERS="${IGNORED_CONTAINERS:-jellyfin-permissions}"
# Containers expected to be running.
EXPECTED_CONTAINERS="${EXPECTED_CONTAINERS:-gluetun app jellyfin caddy tailscale}"
# VPN client container, the VPN-routed app, and that app's health URL.
# The health URL is requested from inside VPN_CONTAINER because the app
# often shares that container's network namespace.
VPN_CONTAINER="${VPN_CONTAINER:-gluetun}"
VPN_APP_CONTAINER="${VPN_APP_CONTAINER:-app}"
VPN_APP_HEALTH_URL="${VPN_APP_HEALTH_URL:-http://127.0.0.1:8080/}"
TAILSCALE_CONTAINER="${TAILSCALE_CONTAINER:-tailscale}"
# Local health endpoints: name|url|accepted HTTP codes
HEALTH_URLS="${HEALTH_URLS:-
jellyfin|http://127.0.0.1:8096/health|200
caddy|http://127.0.0.1:80/|200
}"

# Optional untracked local config. Sourced only when the file exists.
# Keep this file root-owned. Values in the file override the defaults above.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOCAL_CONFIG="${APP_HEALTH_CONFIG:-}"
if [ -z "$LOCAL_CONFIG" ]; then
  if [ -f "$SCRIPT_DIR/app-health-watchdog.local.conf" ]; then
    LOCAL_CONFIG="$SCRIPT_DIR/app-health-watchdog.local.conf"
  elif [ -f /etc/linux-server-watchdogs/app-health-watchdog.local.conf ]; then
    LOCAL_CONFIG="/etc/linux-server-watchdogs/app-health-watchdog.local.conf"
  fi
fi
if [ -n "$LOCAL_CONFIG" ] && [ -f "$LOCAL_CONFIG" ]; then
  # shellcheck source=/dev/null
  . "$LOCAL_CONFIG"
fi

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock -n 9 || exit 0
fi

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S %Z') $*"
  [ "$MODE" = "--dry-run" ] || echo "$line" >> "$LOG_FILE"
  if [ "$MODE" = "--verbose" ] || [ "$MODE" = "--dry-run" ]; then echo "$*"; fi
}

if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ]; then
  mv -f "$LOG_FILE" "${LOG_FILE}.old"
fi

PROBLEMS=()
CHECKED=0

# 1. TrueNAS apps
if command -v midclt >/dev/null 2>&1; then
  APP_LINES=$(midclt call app.query 2>/dev/null | python3 -c 'import json,sys
for a in json.load(sys.stdin): print(a["name"], a["state"])' 2>/dev/null)
  if [ -z "$APP_LINES" ]; then
    PROBLEMS+=("could not read TrueNAS app list (midclt app.query failed)")
  else
    while read -r app state; do
      [ -n "$app" ] || continue
      case " $IGNORED_APPS " in *" $app "*) continue ;; esac
      CHECKED=$((CHECKED + 1))
      [ "$state" = "RUNNING" ] || PROBLEMS+=("TrueNAS app '$app' is $state")
    done <<< "$APP_LINES"
  fi
fi

# 2. Containers: running, health, restart counter increases
PREV_RESTARTS=""
[ -f "$RESTART_STATE" ] && PREV_RESTARTS=$(cat "$RESTART_STATE" 2>/dev/null)
NEW_RESTARTS=""
for c in $EXPECTED_CONTAINERS; do
  CHECKED=$((CHECKED + 1))
  info=$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.RestartCount}}|{{.State.OOMKilled}}' "$c" 2>/dev/null || echo "missing|none|0|false")
  IFS='|' read -r status health restarts oom <<< "$info"
  NEW_RESTARTS+="$c $restarts"$'\n'
  if [ "$status" = "missing" ]; then
    PROBLEMS+=("container $c is missing")
  elif [ "$status" != "running" ]; then
    if [ "$c" = "$VPN_APP_CONTAINER" ]; then
      PROBLEMS+=("container $c is $status (check vpn-watchdog.log for a VPN-leak or heal-limit shutdown)")
    else
      PROBLEMS+=("container $c is $status")
    fi
  fi
  [ "$health" = "unhealthy" ] && PROBLEMS+=("container $c is unhealthy")
  [ "$oom" = "true" ] && PROBLEMS+=("container $c was killed by the OOM killer")
  prev=$(printf '%s' "$PREV_RESTARTS" | awk -v c="$c" '$1 == c {print $2; exit}')
  if [[ "${prev:-}" =~ ^[0-9]+$ ]] && [[ "$restarts" =~ ^[0-9]+$ ]] && [ "$restarts" -gt "$prev" ]; then
    PROBLEMS+=("container $c restart count rose from $prev to $restarts (possible crash loop)")
  fi
done
# Also flag unexpected containers that exist but are stopped, excluding ignored helpers and ignored apps.
while read -r c status; do
  [ -n "$c" ] || continue
  case " $EXPECTED_CONTAINERS $IGNORED_CONTAINERS " in *" $c "*) continue ;; esac
  skip=0
  for ig in $IGNORED_APPS; do case "$c" in *"$ig"*) skip=1 ;; esac; done
  [ "$skip" -eq 1 ] && continue
  PROBLEMS+=("container $c is not in the expected list (status: $status); update EXPECTED_CONTAINERS if it is intentional")
done < <(docker ps -a --format '{{.Names}} {{.Status}}' 2>/dev/null)

# 3. Local HTTP health endpoints
for entry in $HEALTH_URLS; do
  name="${entry%%|*}"; rest="${entry#*|}"; url="${rest%%|*}"; codes="${rest#*|}"
  CHECKED=$((CHECKED + 1))
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$url" 2>/dev/null || echo 000)
  case ",$codes," in *",$code,"*) ;; *) PROBLEMS+=("$name health check failed ($url returned HTTP $code)") ;; esac
done
# VPN-routed app health URL, requested from inside the VPN container.
if [ -n "$VPN_APP_CONTAINER" ] && [ "$(docker inspect -f '{{.State.Running}}' "$VPN_APP_CONTAINER" 2>/dev/null)" = "true" ]; then
  CHECKED=$((CHECKED + 1))
  if ! docker exec "$VPN_CONTAINER" wget -q -O /dev/null -T 10 "$VPN_APP_HEALTH_URL" 2>/dev/null; then
    # 401/403 still proves the endpoint answers; wget fails on those, so retry reading the status line.
    if ! docker exec "$VPN_CONTAINER" sh -c "wget -S -O /dev/null -T 10 '$VPN_APP_HEALTH_URL' 2>&1 | grep -qE 'HTTP/1\\.[01] (200|401|403)'"; then
      PROBLEMS+=("$VPN_APP_CONTAINER health check did not answer on $VPN_APP_HEALTH_URL inside $VPN_CONTAINER")
    fi
  fi
fi
# VPN container health
CHECKED=$((CHECKED + 1))
[ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$VPN_CONTAINER" 2>/dev/null)" = "healthy" ] || PROBLEMS+=("$VPN_CONTAINER is not healthy")
# Tailscale backend state
if [ "$(docker inspect -f '{{.State.Running}}' "$TAILSCALE_CONTAINER" 2>/dev/null)" = "true" ]; then
  CHECKED=$((CHECKED + 1))
  ts=$(docker exec "$TAILSCALE_CONTAINER" tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null)
  [ "$ts" = "Running" ] || PROBLEMS+=("$TAILSCALE_CONTAINER backend state is '${ts:-unknown}'")
fi

# Save state (never in dry-run)
if [ "$MODE" != "--dry-run" ]; then
  printf '%s' "$NEW_RESTARTS" > "$RESTART_STATE" 2>/dev/null || true
fi

# Log problems only when new or changed, and log recovery once, so the log stays readable.
SIG=$(printf '%s\n' "${PROBLEMS[@]:-}" | sort | md5sum | cut -d' ' -f1)
PREV_SIG=""
[ -f "$SIG_FILE" ] && PREV_SIG=$(cat "$SIG_FILE" 2>/dev/null)

if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  msg=$(printf '%s; ' "${PROBLEMS[@]}")
  if [ "$SIG" != "$PREV_SIG" ] || [ "$MODE" = "--verbose" ] || [ "$MODE" = "--dry-run" ]; then
    log "WARNING: ${msg%; }"
  fi
else
  if [ -n "$PREV_SIG" ] && [ "$PREV_SIG" != "$SIG" ]; then
    log "OK: recovered, all $CHECKED checks pass"
  elif [ "$MODE" = "--verbose" ] || [ "$MODE" = "--dry-run" ]; then
    log "OK: all $CHECKED checks pass"
  fi
  now=$(date +%s); last=0
  [ -f "$HEARTBEAT_FILE" ] && last=$(stat -c %Y "$HEARTBEAT_FILE" 2>/dev/null || echo 0)
  if [ "$MODE" != "--dry-run" ] && [ $((now - last)) -ge $((HEARTBEAT_HOURS * 3600 - 600)) ]; then
    log "OK: heartbeat (all $CHECKED checks pass)"
    : > "$HEARTBEAT_FILE" 2>/dev/null || true
  fi
fi
[ "$MODE" = "--dry-run" ] || printf '%s' "$SIG" > "$SIG_FILE" 2>/dev/null || true
exit 0
